import Foundation
import Testing
@testable import BockaCore

/// A plan folder on another machine's file system is not opened.
@Suite struct NetworkMountTests {
    /// Linux's mount table, shortened: a local root, a home served over NFS, a tmpfs inside it, a
    /// Samba share, a mount with a space in its place, and an sshfs mount.
    private let table = """
    25 1 259:2 / / rw,relatime shared:1 - ext4 /dev/nvme0n1p2 rw
    34 25 0:29 / /run rw,nosuid,nodev shared:13 - tmpfs tmpfs rw,size=1k
    90 25 0:55 / /home rw,relatime shared:40 - nfs4 server:/export/home rw,vers=4.2
    91 90 0:56 / /home/me/scratch rw,relatime shared:41 - tmpfs tmpfs rw
    92 25 0:57 / /mnt/share rw,relatime shared:42 - cifs //server/Plans rw,vers=3.1.1
    93 25 0:58 / /mnt/my\\040plans rw,relatime shared:43 - smb3 //server/My\\040Plans rw
    94 25 0:59 / /mnt/far rw,nosuid,nodev,relatime shared:44 - fuse.sshfs me@server:/srv rw,user_id=1000
    95 25 0:60 / /mnt/usb rw,relatime shared:45 - exfat /dev/sda1 rw
    96 25 0:61 / /mnt/tool rw,relatime shared:46 - fuse.some-local-tool tool rw

    """

    @Test func theKindIsTheOneOfTheMountTheFolderIsUnder() {
        func kind(_ path: String) -> String? { NetworkMount.kind(of: path, mountinfo: table) }
        #expect(kind("/srv/plans/one") == nil)
        #expect(kind("/run/user/1000/plan") == nil)
        #expect(kind("/home/me/plan") == "nfs4")
        #expect(kind("/home") == "nfs4")
        // a disk of this machine mounted inside a served folder is this machine's
        #expect(kind("/home/me/scratch/plan") == nil)
        #expect(kind("/mnt/share/Bocka") == "cifs")
        #expect(kind("/mnt/my plans/Bocka") == "smb3")
        #expect(kind("/mnt/far/plan") == "fuse.sshfs")
        #expect(kind("/mnt/usb/plan") == nil)
        #expect(kind("/mnt/tool/plan") == nil)
        // a name that only starts like a mount's place is not under it
        #expect(kind("/mnt/shared-elsewhere/plan") == nil)
        #expect(kind("/homework/plan") == nil)
    }

    @Test func aPlanFolderOnANetworkMountIsNotOpenedAndTheRefusalSaysWhatToDo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-mount-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir, name: "Here")
        #expect(NetworkMount.kind(of: dir) == nil)
        #expect(try Store.load(dir).name == "Here")
        // the same folder, were it on a share: refused before a file of it is read
        do {
            _ = try Store.load(dir, networkKind: { _ in "smbfs" })
            Issue.record("opened through a network mount")
        } catch {
            let said = "\(error)"
            #expect(said.hasPrefix("\(dir.path) is on a network mount (smbfs)."))
            #expect(said.contains("opened only by the machine whose disk holds it"))
            #expect(said.contains("Open a Plan on Another Machine") && said.contains("bocka use ssh://user@host/path/to/plan"))
        }
    }

    @Test func aFolderThatIsNotThereYetIsJudgedByTheNearestOneThatIs() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-none-\(UUID().uuidString)/a/b")
        #expect(NetworkMount.kind(of: missing) == nil)
    }
}
