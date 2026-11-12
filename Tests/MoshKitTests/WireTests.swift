import Foundation
import Testing

@testable import MoshKit

@Suite struct DatagramTests {
    let codec = try! DatagramCodec(key: [UInt8](0x40...0x4f))

    @Test func nonceIsFourZeroBytesThenDirectionAndSequence() {
        #expect(DatagramCodec.nonce(direction: .toServer, sequence: 0) == [UInt8](repeating: 0, count: 12))
        #expect(DatagramCodec.nonce(direction: .toServer, sequence: 0x0123_4567_89ab_cdef) == hex("000000000123456789abcdef"))
        #expect(DatagramCodec.nonce(direction: .toClient, sequence: 5) == hex("000000008000000000000005"))
        #expect(
            DatagramCodec.nonce(direction: .toClient, sequence: DatagramCodec.maxSequence) == hex("00000000ffffffffffffffff"))
        // The two directions never share a nonce.
        #expect(
            DatagramCodec.nonce(direction: .toServer, sequence: 7) != DatagramCodec.nonce(direction: .toClient, sequence: 7))
    }

    /// The datagram for sequence 5 from the server must be exactly what OpenSSL's OCB makes of
    /// the plaintext `timestamp | reply | payload` under nonce `00000000 8000000000000005`
    /// (third cross vector in `AESOCB3Tests`): 15 plaintext bytes (7i + 3).
    @Test func datagramLayoutMatchesAnIndependentImplementation() throws {
        let plaintext = (0..<15).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) }
        let packet = MoshPacket(
            sequence: 5,
            timestamp: UInt16(plaintext[0]) << 8 | UInt16(plaintext[1]),
            timestampReply: UInt16(plaintext[2]) << 8 | UInt16(plaintext[3]),
            payload: Array(plaintext[4...])
        )
        let datagram = try self.codec.seal(direction: .toClient, packet: packet)
        #expect(datagram == hex("8000000000000005" + "6c70ff6a5d0d433d0ff6a94d1ca2ff07048dcd8dbd6e5dbba15d348f953fd6"))
        #expect(try self.codec.open(datagram, from: .toClient) == packet)
    }

    @Test func roundTripAndRejections() throws {
        let packet = MoshPacket(sequence: 42, timestamp: 0x1234, timestampReply: 0xffff, payload: [1, 2, 3])
        let datagram = try self.codec.seal(direction: .toServer, packet: packet)
        #expect(datagram.count == 3 + DatagramCodec.overhead)
        #expect(try self.codec.open(datagram, from: .toServer) == packet)

        // Our own datagram reflected back must not be accepted as one from the server.
        #expect(throws: DatagramCodec.Failure.wrongDirection) { try self.codec.open(datagram, from: .toClient) }
        // Flipping the direction bit breaks authentication.
        var flipped = datagram
        flipped[0] ^= 0x80
        #expect(throws: DatagramCodec.Failure.authenticationFailed) { try self.codec.open(flipped, from: .toClient) }
        // Changing the sequence breaks authentication.
        var resequenced = datagram
        resequenced[7] ^= 1
        #expect(throws: DatagramCodec.Failure.authenticationFailed) { try self.codec.open(resequenced, from: .toServer) }
        #expect(throws: DatagramCodec.Failure.tooShort) { try self.codec.open([1, 2, 3], from: .toServer) }
        // Another key.
        let other = try DatagramCodec(key: [UInt8](repeating: 9, count: 16))
        #expect(throws: DatagramCodec.Failure.authenticationFailed) { try other.open(datagram, from: .toServer) }

        #expect(throws: DatagramCodec.Failure.sequenceOutOfRange) {
            try self.codec.seal(direction: .toServer, packet: MoshPacket(sequence: 1 << 63, timestamp: 0, timestampReply: 0, payload: []))
        }
        #expect(throws: DatagramCodec.Failure.invalidKey) { try DatagramCodec(key: [1, 2, 3]) }
    }

    @Test func garbageDatagramsNeverCrash() {
        var generator = SeededGenerator(seed: 1)
        for _ in 0..<2000 {
            let length = Int.random(in: 0...200, using: &generator)
            let bytes = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
            #expect((try? self.codec.open(bytes, from: .toClient)) == nil)
        }
    }

    @Test func replayWindow() {
        var window = ReplayWindow()
        #expect(window.accept(10) == .newest)
        #expect(window.accept(10) == .rejected)
        #expect(window.accept(12) == .newest)
        #expect(window.accept(11) == .outOfOrder)
        #expect(window.accept(11) == .rejected)
        #expect(window.accept(12) == .rejected)
        #expect(window.accept(9) == .outOfOrder)
        #expect(window.accept(200) == .newest)
        // Inside the 64-entry window but not seen yet.
        #expect(window.accept(137) == .outOfOrder)
        // Too old.
        #expect(window.accept(136) == .rejected)
        #expect(window.accept(12) == .rejected)
        // A far jump (resume) clears the window.
        #expect(window.accept(1 << 61) == .newest)
        #expect(window.accept((1 << 61) - 1) == .outOfOrder)
        #expect(window.highest == 1 << 61)
    }
}

@Suite struct FragmentTests {
    @Test func headerLayout() {
        let fragment = Fragment(id: 0x0102_0304_0506_0708, number: 3, isFinal: true, contents: [0xaa, 0xbb])
        #expect(fragment.encoded() == hex("0102030405060708" + "8003" + "aabb"))
        #expect(Fragment(decoding: fragment.encoded()) == fragment)
        let first = Fragment(id: 1, number: 0, isFinal: false, contents: [])
        #expect(first.encoded() == hex("0000000000000001" + "0000"))
        #expect(Fragment(decoding: [1, 2, 3]) == nil)
    }

    @Test func splitAndReassembleInAnyOrder() throws {
        let data = (0..<1000).map { UInt8(truncatingIfNeeded: $0) }
        let fragments = try #require(Fragment.split(data, id: 7, maxContents: 300))
        #expect(fragments.count == 4)
        #expect(fragments.map(\.number) == [0, 1, 2, 3])
        #expect(fragments.map(\.isFinal) == [false, false, false, true])
        #expect(fragments.allSatisfy { $0.contents.count <= 300 })

        var generator = SeededGenerator(seed: 3)
        for _ in 0..<20 {
            var assembler = FragmentAssembler()
            var result: [UInt8]?
            for fragment in fragments.shuffled(using: &generator) {
                #expect(result == nil)
                result = assembler.add(fragment)
            }
            #expect(result == data)
        }
    }

    @Test func emptyAndExactMultiples() throws {
        let empty = try #require(Fragment.split([], id: 1, maxContents: 10))
        #expect(empty == [Fragment(id: 1, number: 0, isFinal: true, contents: [])])
        let exact = try #require(Fragment.split([UInt8](repeating: 1, count: 20), id: 1, maxContents: 10))
        #expect(exact.count == 2)
        #expect(exact.last?.isFinal == true)
        #expect(Fragment.split([UInt8](repeating: 1, count: 40000), id: 1, maxContents: 1) == nil)
    }

    @Test func duplicatesLossAndNewerInstructions() throws {
        let first = try #require(Fragment.split([UInt8](repeating: 1, count: 30), id: 1, maxContents: 10))
        let second = try #require(Fragment.split([UInt8](repeating: 2, count: 30), id: 2, maxContents: 10))
        var assembler = FragmentAssembler()
        #expect(assembler.add(first[0]) == nil)
        #expect(assembler.add(first[0]) == nil)  // duplicate
        // Fragment 1 of the first instruction is lost; the next instruction starts.
        #expect(assembler.add(second[2]) == nil)
        // A late fragment of the older instruction is ignored.
        #expect(assembler.add(first[1]) == nil)
        #expect(assembler.add(first[2]) == nil)
        #expect(assembler.add(second[0]) == nil)
        #expect(assembler.add(second[1]) == [UInt8](repeating: 2, count: 30))
        // A replayed complete instruction is not delivered again.
        for fragment in second { #expect(assembler.add(fragment) == nil) }
        for fragment in first { #expect(assembler.add(fragment) == nil) }
    }

    @Test func inconsistentFragmentsAreDropped() {
        var assembler = FragmentAssembler()
        #expect(assembler.add(Fragment(id: 5, number: 1, isFinal: true, contents: [2])) == nil)
        // A fragment beyond the final one.
        #expect(assembler.add(Fragment(id: 5, number: 4, isFinal: false, contents: [9])) == nil)
        // A size limit.
        var small = FragmentAssembler(maxTotalBytes: 10)
        #expect(small.add(Fragment(id: 1, number: 0, isFinal: false, contents: [UInt8](repeating: 0, count: 8))) == nil)
        #expect(small.add(Fragment(id: 1, number: 1, isFinal: true, contents: [UInt8](repeating: 0, count: 8))) == nil)
    }
}

@Suite struct ProtobufTests {
    @Test func instructionRoundTrip() throws {
        var instruction = TransportInstruction()
        instruction.oldNumber = 3
        instruction.newNumber = 300
        instruction.ackNumber = UInt64.max
        instruction.throwawayNumber = 1 << 40
        instruction.diff = [1, 2, 3]
        instruction.chaff = [9, 9]
        let decoded = try TransportInstruction(decoding: instruction.encoded())
        #expect(decoded == instruction)
    }

    /// Byte-exact output of our writer for the field values of a stock session's first
    /// instruction (observed: version 2, 0 -> 1, ack 0, throwaway 0, diff = resize 80x24).
    /// The stock server accepts exactly these bytes (interop tests).
    @Test func knownEncoding() throws {
        var instruction = TransportInstruction()
        instruction.newNumber = 1
        instruction.diff = UserMessage(actions: [.resize(cols: 80, rows: 24)]).encoded()
        #expect(instruction.diff == hex("0a06" + "1a04" + "2850" + "3018"))
        #expect(instruction.encoded() == hex("0802" + "1000" + "1801" + "2000" + "2800" + "3208" + "0a061a0428503018"))

        let keys = UserMessage(actions: [.keys(Array("ls\r".utf8))]).encoded()
        #expect(keys == hex("0a07" + "1205" + "2203" + "6c730d"))
        // Varints above one byte, including the shutdown number.
        instruction.newNumber = UInt64.max
        instruction.oldNumber = 300
        #expect(instruction.encoded().starts(with: hex("0802" + "10ac02" + "18ffffffffffffffffff01")))
    }

    @Test func userMessageRoundTrip() throws {
        let message = UserMessage(actions: [
            .keys(Array("héllo €".utf8)), .resize(cols: 132, rows: 43), .keys([0x1b, 0x5b, 0x41]), .resize(cols: 1, rows: 1),
        ])
        #expect(try UserMessage(decoding: message.encoded()) == message)
    }

    @Test func hostMessageDecoding() throws {
        let message = HostMessage(operations: [
            .resize(cols: 100, rows: 30), .hostBytes(Array("\u{1b}[H\u{1b}[2Jhi".utf8)), .echoAck(77),
        ])
        #expect(try HostMessage(decoding: message.encoded()) == message)
        // As observed from stock mosh-server: echo ack (7 -> 8) before host bytes (2 -> 4).
        let wire = hex("0a04" + "3a02" + "4003" + "0a07" + "1205" + "2203" + "36360a")
        #expect(try HostMessage(decoding: wire) == HostMessage(operations: [.echoAck(3), .hostBytes(Array("66\n".utf8))]))
    }

    @Test func unknownFieldsAreSkipped() throws {
        var writer = Protobuf.Writer()
        writer.varint(field: 1, 2)
        writer.varint(field: 99, 12345)  // unknown varint
        writer.bytes(field: 100, [1, 2, 3])  // unknown bytes
        writer.varint(field: 3, 9)
        var bytes = writer.bytes
        bytes += [0x91, 0x03, 1, 2, 3, 4, 5, 6, 7, 8]  // field 50, fixed64 (tag 401 as a varint)
        bytes += [0x9d, 0x03, 1, 2, 3, 4]  // field 51, fixed32 (tag 413)
        writer = Protobuf.Writer()
        writer.varint(field: 4, 7)
        bytes += writer.bytes
        let instruction = try TransportInstruction(decoding: bytes)
        #expect(instruction.protocolVersion == 2)
        #expect(instruction.newNumber == 9)
        #expect(instruction.ackNumber == 7)

        // Unknown extensions inside a host message.
        var inner = Protobuf.Writer()
        inner.bytes(field: 42, [1, 2])
        inner.varint(field: 43, 5)
        var body = Protobuf.Writer()
        body.bytes(field: 4, Array("x".utf8))
        body.varint(field: 77, 1)
        inner.bytes(field: 2, body.bytes)
        var outer = Protobuf.Writer()
        outer.bytes(field: 1, inner.bytes)
        outer.varint(field: 9, 1)
        #expect(try HostMessage(decoding: outer.bytes) == HostMessage(operations: [.hostBytes(Array("x".utf8))]))
    }

    @Test func malformedInputThrows() {
        // Truncated varint, truncated length, length beyond the end, group wire types, field 0.
        let cases: [[UInt8]] = [
            [0x08], [0x08, 0x80], [0x32], [0x32, 0x05, 1, 2], [0x32, 0xff, 0xff, 0xff, 0xff, 0x0f],
            [0x0b], [0x0c], [0x0e], [0x0f], [0x00, 0x01],
            [0x08, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f],  // varint too long
            [0x08, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02],  // overflows 64 bits
            [0x09, 1, 2, 3],  // truncated fixed64
            [0x10, 0x01, 0x12, 0x01, 0x00],  // field 2 with the wrong wire type
        ]
        for bytes in cases {
            #expect(throws: Protobuf.Failure.self, "\(bytes)") { try TransportInstruction(decoding: bytes) }
        }
        // A host message whose known field has the wrong wire type.
        #expect(throws: Protobuf.Failure.self) { try HostMessage(decoding: [0x08, 0x01]) }
        // The maximum varint is fine.
        #expect((try? TransportInstruction(decoding: hex("18ffffffffffffffffff01")))?.newNumber == UInt64.max)
    }

    @Test func truncatedAndRandomInputNeverCrashes() throws {
        var instruction = TransportInstruction()
        instruction.newNumber = 5
        instruction.diff = HostMessage(operations: [
            .resize(cols: 80, rows: 24), .hostBytes([UInt8](repeating: 0x41, count: 300)), .echoAck(4),
        ]).encoded()
        instruction.chaff = [1, 2, 3, 4]
        let valid = instruction.encoded()
        for length in 0..<valid.count {
            let prefix = Array(valid.prefix(length))
            if let decoded = try? TransportInstruction(decoding: prefix) {
                _ = try? HostMessage(decoding: decoded.diff)
                _ = try? UserMessage(decoding: decoded.diff)
            }
        }
        var generator = SeededGenerator(seed: 99)
        for _ in 0..<5000 {
            var mutated = valid
            for _ in 0..<Int.random(in: 1...4, using: &generator) {
                mutated[Int.random(in: 0..<mutated.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            }
            if let decoded = try? TransportInstruction(decoding: mutated) {
                _ = try? HostMessage(decoding: decoded.diff)
                _ = try? UserMessage(decoding: decoded.diff)
            }
            let length = Int.random(in: 0...64, using: &generator)
            let garbage = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
            _ = try? TransportInstruction(decoding: garbage)
            _ = try? HostMessage(decoding: garbage)
            _ = try? UserMessage(decoding: garbage)
        }
    }
}

@Suite struct ZlibTests {
    /// 1500 bytes with a skewed alphabet; zlib level 9 encodes them with a dynamic Huffman block.
    static let plain: [UInt8] = (0..<1500).map { (i: Int) -> UInt8 in
        if i % 5 == 0 { return 32 }
        let letter: Int = (i * i + i / 7) % 11
        return UInt8(letter + 97)
    }
    static let dynamicStream = hex(
        "78daedd1bb1144310843d1566e6b1883f9f49faf8ad8f025248cf1d1881393dcb7c9f13432cb881b45bf1a3a43dbedd6a8c7862d27ad99f31cf37266bd708fc6ec0479ef23fd685b99d88b4b9d7e8c779273975e8d571bec9ea46b0e6ee6f8ce52e14e5f1363f22299166985640fc98ede8e23d920d9225921d9225921992199165e816417c906c916c912c90ac902c9a4574c246b242b24332433247b8aa58092399205921d24bb4876f465e99e622259eb8537925d245372c544b2836483643aaa98f285ee29265f015f015f015f01ff2fe0074c4903b5"
    )
    /// "The quick brown fox…" x 6, bytes 0…255, an escape sequence x 20: fixed Huffman block.
    static let fixedStream = hex(
        "78010bc94855282ccd4cce56482aca2fcf5348cbaf50c82acd2d2856c82f4b2d5228014ae72456552aa4e4a7eb29840c77c50c8c4ccc2cac6cec1c9c5cdc3cbc7cfc028242c222a262e2129252d232b272f20a8a4aca2aaa6aea1a9a5ada3aba7afa068646c626a666e6169656d636b676f60e8e4ece2eae6eee1e9e5ede3ebe7efe018141c121a161e1119151d131b171f1098949c929a969e9199959d939b979f9058545c525a565e5159555d535b575f50d8d4dcd2dad6ded1d9d5ddd3dbd7dfd13264e9a3c65eab4e93366ce9a3d67eebcf90b162e5abc64e9b2e52b56ae5abd66edbaf51b366edabc65ebb6ed3b76eedabd67efbefd070e1e3a7ce4e8b1e3274e9e3a7de6ecb9f3172e5eba7ce5eab5eb376edeba7de7eebdfb0f1e3e7afce4e9b3e72f5ebe7afde6edbbf71f3e7efafce5ebb7ef3f7efefafde7efbfffd2d106b9d2d186d6861e439b050090221112"
    )
    static var fixedPlain: [UInt8] {
        var bytes = [UInt8]()
        for _ in 0..<6 { bytes += Array("The quick brown fox jumps over the lazy dog. ".utf8) }
        bytes += [UInt8](0...255)
        for _ in 0..<20 { bytes += Array("\u{1b}[0m\u{1b}[1;1H".utf8) }
        return bytes
    }

    @Test func inflatesStreamsFromRealZlib() throws {
        #expect(try Zlib.decompress(Self.dynamicStream, maxOutput: 1 << 20) == Self.plain)
        #expect(try Zlib.decompress(Self.fixedStream, maxOutput: 1 << 20) == Self.fixedPlain)
    }

    @Test func storedRoundTrip() throws {
        for length in [0, 1, 100, 65535, 65536, 200_000] {
            let data: [UInt8] = (0..<length).map { (i: Int) -> UInt8 in
                let mixed: Int = i &* 31 &+ (i >> 8)
                return UInt8(truncatingIfNeeded: mixed)
            }
            let compressed = Zlib.compress(data)
            #expect(compressed.prefix(2) == [0x78, 0x01])
            #expect(try Zlib.decompress(compressed, maxOutput: 1 << 20) == data, "length \(length)")
        }
    }

    @Test func adler32KnownValues() {
        #expect(Zlib.adler32([]) == 1)
        #expect(Zlib.adler32(Array("Wikipedia".utf8)) == 0x11E6_0398)
    }

    @Test func outputLimit() {
        #expect(throws: Zlib.Failure.outputTooLarge) { try Zlib.decompress(Self.dynamicStream, maxOutput: 1499) }
        #expect(throws: Zlib.Failure.outputTooLarge) { try Zlib.decompress(Self.fixedStream, maxOutput: 10) }
        #expect(throws: Zlib.Failure.outputTooLarge) {
            try Zlib.decompress(Zlib.compress([UInt8](repeating: 1, count: 100)), maxOutput: 99)
        }
    }

    @Test func rejectsCorruptStreams() {
        #expect(throws: Zlib.Failure.truncated) { try Zlib.decompress([0x78], maxOutput: 100) }
        #expect(throws: Zlib.Failure.invalidHeader) { try Zlib.decompress([0x79, 0x9c, 3, 0, 0, 0, 0, 1], maxOutput: 100) }
        #expect(throws: Zlib.Failure.invalidHeader) { try Zlib.decompress([0x78, 0x9d, 3, 0, 0, 0, 0, 1], maxOutput: 100) }
        // Wrong checksum.
        var stream = Self.dynamicStream
        stream[stream.count - 1] ^= 1
        #expect(throws: Zlib.Failure.checksumMismatch) { try Zlib.decompress(stream, maxOutput: 1 << 20) }
        // Trailing data.
        #expect(throws: Zlib.Failure.invalidBlock) { try Zlib.decompress(Self.dynamicStream + [0], maxOutput: 1 << 20) }
        // Reserved block type 3.
        #expect(throws: Zlib.Failure.invalidBlock) { try Zlib.decompress([0x78, 0x9c, 0x07, 0, 0, 0, 0, 1], maxOutput: 100) }
        // A distance that points before the start of the output (fixed block: length 3, distance 1).
        #expect(throws: Zlib.Failure.invalidDistance) {
            try Zlib.decompress([0x78, 0x9c, 0x03, 0x02, 0x00, 0, 0, 0, 1], maxOutput: 100)
        }
    }

    @Test func truncatedAndMutatedStreamsNeverCrash() {
        for stream in [Self.dynamicStream, Self.fixedStream] {
            for length in 0..<stream.count {
                #expect((try? Zlib.decompress(Array(stream.prefix(length)), maxOutput: 1 << 16)) == nil)
            }
            var generator = SeededGenerator(seed: 5)
            for _ in 0..<3000 {
                var mutated = stream
                for _ in 0..<Int.random(in: 1...3, using: &generator) {
                    mutated[Int.random(in: 2..<mutated.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
                }
                // Must either fail or produce bounded output; the checksum catches most.
                if let output = try? Zlib.decompress(mutated, maxOutput: 1 << 16) {
                    #expect(output.count <= 1 << 16)
                }
            }
        }
    }
}
