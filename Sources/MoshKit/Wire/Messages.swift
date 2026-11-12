import Foundation

/// The SSP transport instruction carried (zlib-compressed, possibly fragmented) in datagrams.
/// Field numbers: `docs/mosh-provenance.md`, rule W-7.
struct TransportInstruction: Equatable, Sendable {
    /// The only protocol version stock mosh 1.4.0 speaks.
    static let protocolVersion: UInt64 = 2
    /// `newNumber` of a shutdown request, and `ackNumber` of its acknowledgement.
    static let shutdownNumber = UInt64.max

    var protocolVersion: UInt64 = TransportInstruction.protocolVersion
    /// The state the diff applies to.
    var oldNumber: UInt64 = 0
    /// The state the diff produces.
    var newNumber: UInt64 = 0
    /// The newest state of the peer that the sender holds.
    var ackNumber: UInt64 = 0
    /// The peer may forget its own states below this number.
    var throwawayNumber: UInt64 = 0
    /// A serialized ``UserMessage`` (client to server) or ``HostMessage`` (server to client).
    var diff: [UInt8] = []
    /// Random padding that hides the exact length.
    var chaff: [UInt8] = []

    func encoded() -> [UInt8] {
        var writer = Protobuf.Writer()
        writer.varint(field: 1, self.protocolVersion)
        writer.varint(field: 2, self.oldNumber)
        writer.varint(field: 3, self.newNumber)
        writer.varint(field: 4, self.ackNumber)
        writer.varint(field: 5, self.throwawayNumber)
        if !self.diff.isEmpty { writer.bytes(field: 6, self.diff) }
        if !self.chaff.isEmpty { writer.bytes(field: 7, self.chaff) }
        return writer.bytes
    }

    init() {}

    init(decoding bytes: [UInt8]) throws {
        var reader = Protobuf.Reader(bytes)
        // Absent fields keep the Protocol Buffers default (zero / empty); for a repeated
        // scalar field the last value wins.
        self.protocolVersion = 0
        while let (field, value) = try reader.next() {
            switch (field, value) {
            case (1, .varint(let v)): self.protocolVersion = v
            case (2, .varint(let v)): self.oldNumber = v
            case (3, .varint(let v)): self.newNumber = v
            case (4, .varint(let v)): self.ackNumber = v
            case (5, .varint(let v)): self.throwawayNumber = v
            case (6, .bytes(let v)): self.diff = Array(v)
            case (7, .bytes(let v)): self.chaff = Array(v)
            case (1...7, _): throw Protobuf.Failure.unexpectedWireType
            default: break  // unknown field
            }
        }
    }
}

/// One user event in the client's input stream.
enum UserAction: Equatable, Sendable {
    case keys([UInt8])
    case resize(cols: Int, rows: Int)
}

/// Client to server diff: an ordered list of user events (rule W-8).
struct UserMessage: Equatable, Sendable {
    var actions: [UserAction] = []

    func encoded() -> [UInt8] {
        var writer = Protobuf.Writer()
        for action in self.actions {
            var instruction = Protobuf.Writer()
            switch action {
            case .keys(let bytes):
                var keystroke = Protobuf.Writer()
                keystroke.bytes(field: 4, bytes)
                instruction.bytes(field: 2, keystroke.bytes)
            case .resize(let cols, let rows):
                var resize = Protobuf.Writer()
                resize.varint(field: 5, UInt64(clamping: cols))
                resize.varint(field: 6, UInt64(clamping: rows))
                instruction.bytes(field: 3, resize.bytes)
            }
            writer.bytes(field: 1, instruction.bytes)
        }
        return writer.bytes
    }

    init(actions: [UserAction] = []) {
        self.actions = actions
    }

    /// Only the tests (the scripted server) decode user messages.
    init(decoding bytes: [UInt8]) throws {
        var reader = Protobuf.Reader(bytes)
        while let (field, value) = try reader.next() {
            guard field == 1, case .bytes(let instruction) = value else { continue }
            var inner = Protobuf.Reader(instruction)
            while let (extensionField, extensionValue) = try inner.next() {
                guard case .bytes(let body) = extensionValue else { continue }
                var bodyReader = Protobuf.Reader(body)
                switch extensionField {
                case 2:
                    var keys = [UInt8]()
                    while let (f, v) = try bodyReader.next() {
                        if f == 4, case .bytes(let b) = v { keys.append(contentsOf: b) }
                    }
                    self.actions.append(.keys(keys))
                case 3:
                    var cols = 0
                    var rows = 0
                    while let (f, v) = try bodyReader.next() {
                        if f == 5, case .varint(let n) = v { cols = Int(clamping: n) }
                        if f == 6, case .varint(let n) = v { rows = Int(clamping: n) }
                    }
                    self.actions.append(.resize(cols: cols, rows: rows))
                default:
                    break
                }
            }
        }
    }
}

/// One operation in a server to client diff (rule W-9).
enum HostOperation: Equatable, Sendable {
    /// Terminal escape bytes that turn the base screen into the new screen.
    case hostBytes([UInt8])
    /// The terminal size of the new state. A diff with a size change repaints the whole screen.
    case resize(cols: Int, rows: Int)
    /// The newest client input state the remote application has seen (used for local echo
    /// prediction, which Moshammer does not do).
    case echoAck(UInt64)
}

/// Server to client diff.
struct HostMessage: Equatable, Sendable {
    var operations: [HostOperation] = []

    init(operations: [HostOperation] = []) {
        self.operations = operations
    }

    init(decoding bytes: [UInt8]) throws {
        var reader = Protobuf.Reader(bytes)
        while let (field, value) = try reader.next() {
            guard field == 1 else { continue }
            guard case .bytes(let instruction) = value else { throw Protobuf.Failure.unexpectedWireType }
            var inner = Protobuf.Reader(instruction)
            while let (extensionField, extensionValue) = try inner.next() {
                guard [2, 3, 7].contains(extensionField) else { continue }
                guard case .bytes(let body) = extensionValue else { throw Protobuf.Failure.unexpectedWireType }
                var bodyReader = Protobuf.Reader(body)
                switch extensionField {
                case 2:
                    while let (f, v) = try bodyReader.next() {
                        guard f == 4 else { continue }
                        guard case .bytes(let b) = v else { throw Protobuf.Failure.unexpectedWireType }
                        self.operations.append(.hostBytes(Array(b)))
                    }
                case 3:
                    var cols: UInt64 = 0
                    var rows: UInt64 = 0
                    while let (f, v) = try bodyReader.next() {
                        guard f == 5 || f == 6 else { continue }
                        guard case .varint(let n) = v else { throw Protobuf.Failure.unexpectedWireType }
                        if f == 5 { cols = n } else { rows = n }
                    }
                    self.operations.append(.resize(cols: Int(clamping: cols), rows: Int(clamping: rows)))
                default:
                    while let (f, v) = try bodyReader.next() {
                        guard f == 8 else { continue }
                        guard case .varint(let n) = v else { throw Protobuf.Failure.unexpectedWireType }
                        self.operations.append(.echoAck(n))
                    }
                }
            }
        }
    }

    /// Only the tests (the scripted server) encode host messages.
    func encoded() -> [UInt8] {
        var writer = Protobuf.Writer()
        for operation in self.operations {
            var instruction = Protobuf.Writer()
            switch operation {
            case .hostBytes(let bytes):
                var body = Protobuf.Writer()
                body.bytes(field: 4, bytes)
                instruction.bytes(field: 2, body.bytes)
            case .resize(let cols, let rows):
                var body = Protobuf.Writer()
                body.varint(field: 5, UInt64(clamping: cols))
                body.varint(field: 6, UInt64(clamping: rows))
                instruction.bytes(field: 3, body.bytes)
            case .echoAck(let number):
                var body = Protobuf.Writer()
                body.varint(field: 8, number)
                instruction.bytes(field: 7, body.bytes)
            }
            writer.bytes(field: 1, instruction.bytes)
        }
        return writer.bytes
    }
}
