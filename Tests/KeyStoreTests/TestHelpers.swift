import Foundation

func hex(_ string: String) -> [UInt8] {
    var bytes: [UInt8] = []
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        bytes.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return bytes
}

/// Splits an SSH wire buffer into its `string` fields (test helper).
func sshStrings(_ data: Data) -> [[UInt8]] {
    var bytes = Array(data)[...]
    var out: [[UInt8]] = []
    while bytes.count >= 4 {
        let length = bytes.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        bytes = bytes.dropFirst(4)
        out.append(Array(bytes.prefix(length)))
        bytes = bytes.dropFirst(length)
    }
    return out
}

let sshKeygenPath = "/usr/bin/ssh-keygen"
let sshKeygenAvailable = FileManager.default.isExecutableFile(atPath: sshKeygenPath)
