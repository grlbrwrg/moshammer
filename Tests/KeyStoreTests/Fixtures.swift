// TEST-ONLY KEY MATERIAL. DO NOT USE THESE KEYS FOR ANYTHING.
//
// Generated once with OpenSSH_10.2p1 `ssh-keygen` (see the command next to each fixture) and
// checked in so CI does not need ssh-keygen. Passphrase for encrypted fixtures: "test-passphrase".
// Expected fingerprints are the output of `ssh-keygen -lf <file>.pub`.

enum Fixtures {
    static let passphrase = "test-passphrase"

    /// `ssh-keygen -t ed25519 -N "" -C test-only-ed25519-plain`
    static let ed25519Plain = Fixture(
        privateKey: """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
            QyNTUxOQAAACA0jwYoZ6z1TzXpPNgX9fwq5vFS/BUCk9bvyJ6tebe8CAAAAKAGghQzBoIU
            MwAAAAtzc2gtZWQyNTUxOQAAACA0jwYoZ6z1TzXpPNgX9fwq5vFS/BUCk9bvyJ6tebe8CA
            AAAEDiX82OvCsmkATKFb0EQ+hPO0vA1BHAIF7I0jB8dDmOzTSPBihnrPVPNek82Bf1/Crm
            8VL8FQKT1u/Inq15t7wIAAAAF3Rlc3Qtb25seS1lZDI1NTE5LXBsYWluAQIDBAUG
            -----END OPENSSH PRIVATE KEY-----
            """,
        publicKeyLine: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDSPBihnrPVPNek82Bf1/Crm8VL8FQKT1u/Inq15t7wI test-only-ed25519-plain",
        fingerprint: "SHA256:xDnmxbYIhV8AYz3Vzk4FbBV8B5CkXGGQHW7QEh2Yezg"
    )

    /// `ssh-keygen -t ed25519 -N test-passphrase -Z aes256-ctr -C test-only-ed25519-ctr`
    static let ed25519CTR = Fixture(
        privateKey: """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABDbzvEZ1w
            y+k4Oz8C3CDL6eAAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAINYouslX+iYnvII+
            +GyglVj+5ecxkTQ4AyuNR7t5ppt4AAAAoGJktO3rjs+DbULD9+WBNuH78pZar4DMHMKVWM
            FlQafjNKK4yx5uqfoQ5SAGLTae79LaezagMQRVD9TZiahh7hLsqobN150SSSLye+s22hSn
            hxtfLT+XwiiHIawr5xAEHuqBGXoRKNgLCn0kGcVWWUWSZzopxOx4ne09KwgT0AI6mqS5mQ
            CJxdWp5+X0TIDLfNMih5IfUHrMiohhV9V53/Q=
            -----END OPENSSH PRIVATE KEY-----
            """,
        publicKeyLine: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINYouslX+iYnvII++GyglVj+5ecxkTQ4AyuNR7t5ppt4 test-only-ed25519-ctr",
        fingerprint: "SHA256:pbnTkS8exziaDkfJPI3cBjzC/mo09RdDyqFTiGqF+vY"
    )

    /// `ssh-keygen -t ed25519 -N test-passphrase -Z aes256-gcm@openssh.com -C test-only-ed25519-gcm`
    static let ed25519GCM = Fixture(
        privateKey: """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAAFmFlczI1Ni1nY21Ab3BlbnNzaC5jb20AAAAGYmNyeXB0AA
            AAGAAAABDj+T13RNN63/gFL0uGxv8oAAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAA
            IMZtlRnk6VELlYe8yh1D5Dbdxswk47RjzhkOMk8nc+JsAAAAoKxuA+3U9U2cZeCCyxUxlY
            f8oNbTId2fqTAB/3wZpp+79Q5ZBIjL5v/7V61w+WH3I7EFi27QUiKtJ77uXwuV2iB2NuvI
            Tw5/WQo50sfVyymCebsHr6FLGfw2zmhZVUlF8QYWcxNiba9scVr7dUaiPN0iTz6zUSrDCl
            0c7IAsCKSlYPklLt0sJ5oyxu3ovNDFS8P1ei5x7+d0+0juQUuzjEzXL10ZkG2RTlfavB1x
            1il8
            -----END OPENSSH PRIVATE KEY-----
            """,
        publicKeyLine: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMZtlRnk6VELlYe8yh1D5Dbdxswk47RjzhkOMk8nc+Js test-only-ed25519-gcm",
        fingerprint: "SHA256:6gAeC4v+6hQnOwKILNwRM9u4aMLWfu0qZeQlHBRJtqg"
    )

    /// `ssh-keygen -t ecdsa -b 256 -N "" -C test-only-ecdsa-plain`
    static let ecdsaPlain = Fixture(
        privateKey: """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAaAAAABNlY2RzYS
            1zaGEyLW5pc3RwMjU2AAAACG5pc3RwMjU2AAAAQQSTTOnC+G6J29jnE/dK4nUuP+e3huWr
            OPxDoRNGq2cgVEN5XHpTjqWhxtyd5gAOOpiJ8HvvLOKPJrUqVgBGy8caAAAAsPnxzNH58c
            zRAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBJNM6cL4bonb2OcT
            90ridS4/57eG5as4/EOhE0arZyBUQ3lcelOOpaHG3J3mAA46mInwe+8s4o8mtSpWAEbLxx
            oAAAAgLuS7nkOOZVymXPchgXE0+yy6NWYxTWd3vZM5RSLPqZkAAAAVdGVzdC1vbmx5LWVj
            ZHNhLXBsYWluAQID
            -----END OPENSSH PRIVATE KEY-----
            """,
        publicKeyLine: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBJNM6cL4bonb2OcT90ridS4/57eG5as4/EOhE0arZyBUQ3lcelOOpaHG3J3mAA46mInwe+8s4o8mtSpWAEbLxxo= test-only-ecdsa-plain",
        fingerprint: "SHA256:TLoIlQsG8TO4SrgLahFEIMBQ2O2G/Uv7SyqOqWJLGG4"
    )

    /// `ssh-keygen -t ecdsa -b 256 -N test-passphrase -Z aes256-ctr -C test-only-ecdsa-ctr`
    static let ecdsaCTR = Fixture(
        privateKey: """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABD69i9Bsb
            b8g7B3cJg4kaNvAAAAGAAAAAEAAABoAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlz
            dHAyNTYAAABBBM4zlq9l756+g4PwN9T96zYnKaOKuM3NoEV2rHtcpGJYwT45fNWdoMKt0t
            QUYBe06Alm/HG5ihb0ktGm2ZYTF8cAAACwwJmNvhyKRDOTYlG3H1tNc+FMbXasFqPZhahb
            pK11JEqWP3Bg5WM684CBYM/mYomE8yiQ53mVazRg6o3g8nN2d5/HvaIkCmXvFR9ZfeZ2TJ
            tEJ2OfviOL7GYGfrOuAEjl0FQYzoO7/IB675dc7B8kO/scO2afciQax22O/DXLvab4IMXI
            BP5fDiaGdmPXxh73gHmEcpjkDLn5q0GhKzWnBQa1h7TkyIDTIE0pt+XlqtY=
            -----END OPENSSH PRIVATE KEY-----
            """,
        publicKeyLine: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBM4zlq9l756+g4PwN9T96zYnKaOKuM3NoEV2rHtcpGJYwT45fNWdoMKt0tQUYBe06Alm/HG5ihb0ktGm2ZYTF8c= test-only-ecdsa-ctr",
        fingerprint: "SHA256:RgUUT/m1A4enp9EmGHtgfuRD5liu4iITRAPgxDQ4R60"
    )

    /// `ssh-keygen -t rsa -b 2048 -N "" -C test-only-rsa`
    static let rsaPlain = Fixture(
        privateKey: """
            -----BEGIN OPENSSH PRIVATE KEY-----
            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
            -----END OPENSSH PRIVATE KEY-----
            """,
        publicKeyLine: "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCxFVI8cLp5VZwVhHkEZTdiIEEqAhJPHu4iaYLrQG1xnOfrD8bohunvW7BOwKuxEo3ZTc08BM64tb25wPDCtK4hgGZ+ZHOkqYNmCJyunGv2O4i4ooQRjWusTGFJ8ls+ZH8mOLSVliOI3m0a9O0HBcyS1XN/6apLimAqs7eLIEx3OXerGnwCdn8Mq7/Wny83JJBvM3XkG1ZjxMMN6LvZ1RZTsLyQwZ/3TGsm3153F1CS3lCLEKvmm/awwfRnLyEHDUMHtmVv7BhhvUzBgWxkKAMs+IzoHbBwUeyagCXzDFIx/dvNVzoRTMyZBXv0C32pmETl7eLVXplvAXCVzmeigNjH test-only-rsa",
        fingerprint: "SHA256:LsIkHLTL6KreoNFWUlGcgqhGZE6u4dSclYOBfXjB/KU"
    )

}

struct Fixture: Sendable {
    let privateKey: String
    let publicKeyLine: String
    let fingerprint: String
}
