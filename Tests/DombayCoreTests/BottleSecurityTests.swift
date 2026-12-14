import Foundation
import Testing
@testable import DombayCore

@Suite struct BottleSecurityTests {
    /// A bottle like Wine makes it, with Mac-style links to an outside folder.
    private func wineLikeBottle(_ box: WineSandbox) throws -> (bottle: Bottle, secret: URL) {
        let bottle = try box.bottle()
        let b = bottle.url
        try box.dir(b.appendingPathComponent("drive_c/users/me"))
        try box.dir(b.appendingPathComponent("dosdevices"))
        try box.link(b.appendingPathComponent("dosdevices/c:"), to: "../drive_c")
        try box.link(b.appendingPathComponent("dosdevices/z:"), to: box.outside.path)
        try box.link(b.appendingPathComponent("dosdevices/d:"), to: box.outside.path)
        try box.link(b.appendingPathComponent("dosdevices/d::"), to: "/dev/null")
        for name in ["Desktop", "Documents", "Downloads", "Music", "Pictures", "Videos", "Extra"] {
            try box.link(b.appendingPathComponent("drive_c/users/me/\(name)"), to: box.outside.path)
        }
        let secret = box.outside.appendingPathComponent("secret.txt")
        try "secret".write(to: secret, atomically: true, encoding: .utf8)
        return (bottle, secret)
    }

    @Test func removesEveryDriveLinkExceptCAndKeepsTargets() throws {
        let box = try WineSandbox()
        let (bottle, secret) = try wineLikeBottle(box)
        let report = try BottleSecurity.secure(bottle)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        #expect(try box.fm.contentsOfDirectory(atPath: dos.path) == ["c:"])
        #expect(report.removedLinks == ["dosdevices/d:", "dosdevices/d::", "dosdevices/z:"])
        #expect(box.text(secret) == "secret")
        #expect(box.exists(URL(fileURLWithPath: "/dev/null")))
    }

    @Test func replacesOutsideUserFolderLinksWithPrivateFolders() throws {
        let box = try WineSandbox()
        let (bottle, secret) = try wineLikeBottle(box)
        let me = bottle.url.appendingPathComponent("drive_c/users/me")
        // Existing real folder with content, a link inside the bottle, a dangling link, a plain file.
        try box.dir(me.appendingPathComponent("AppData"))
        try "mine".write(to: me.appendingPathComponent("AppData/f.txt"), atomically: true, encoding: .utf8)
        try box.fm.removeItem(at: me.appendingPathComponent("Music"))
        try box.dir(me.appendingPathComponent("Music"))
        try "song".write(to: me.appendingPathComponent("Music/s.txt"), atomically: true, encoding: .utf8)
        try box.link(me.appendingPathComponent("Inside"), to: "AppData")
        try box.fm.removeItem(at: me.appendingPathComponent("Extra"))
        try box.link(me.appendingPathComponent("Dangling"), to: box.root.appendingPathComponent("nowhere").path)
        try "f".write(to: me.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)

        let report = try BottleSecurity.secure(bottle)

        for name in ["Desktop", "Documents", "Downloads", "Pictures", "Videos", "Dangling"] {
            let url = me.appendingPathComponent(name)
            #expect(box.isDir(url) && !box.isLink(url), "\(name)")
            #expect(try box.fm.contentsOfDirectory(atPath: url.path).isEmpty)
            #expect((try box.fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) == 0o700)
        }
        #expect(report.replacedFolders.count == 6)
        #expect(box.text(me.appendingPathComponent("AppData/f.txt")) == "mine")
        #expect(box.text(me.appendingPathComponent("Music/s.txt")) == "song")
        #expect(box.isLink(me.appendingPathComponent("Inside")))
        #expect(box.text(me.appendingPathComponent("file.txt")) == "f")
        #expect(box.text(secret) == "secret")
        #expect(try box.fm.contentsOfDirectory(atPath: box.outside.path) == ["secret.txt"])
    }

    @Test func isSafeToRepeat() throws {
        let box = try WineSandbox()
        let (bottle, _) = try wineLikeBottle(box)
        try BottleSecurity.secure(bottle)
        let again = try BottleSecurity.secure(bottle)
        #expect(again == SecurityReport())
    }

    @Test func emptyBottleIsFine() throws {
        let box = try WineSandbox()
        #expect(try BottleSecurity.secure(try box.bottle()) == SecurityReport())
    }

    @Test func cMustPointToOwnDriveC() throws {
        let box = try WineSandbox()
        let (bottle, secret) = try wineLikeBottle(box)
        let c = bottle.url.appendingPathComponent("dosdevices/c:")
        for target in [box.outside.path, "../../Outside", "../drive_c/users", "drive_c"] {
            try box.fm.removeItem(at: c)
            try box.link(c, to: target)
            #expect(throws: WineError.driveCDoesNotPointHome(target)) { try BottleSecurity.secure(bottle) }
            // Refused before changing anything.
            #expect(box.isLink(bottle.url.appendingPathComponent("dosdevices/z:")))
            #expect(box.isLink(bottle.url.appendingPathComponent("drive_c/users/me/Desktop")))
        }
        #expect(box.text(secret) == "secret")
        // An absolute link to its own drive_c is fine, also via a path with links in it.
        try box.fm.removeItem(at: c)
        try box.link(c, to: bottle.url.appendingPathComponent("drive_c").path)
        try BottleSecurity.secure(bottle)
        try box.fm.removeItem(at: c)
        try box.link(c, to: bottle.url.resolvingSymlinksInPath().appendingPathComponent("drive_c").path)
        try BottleSecurity.secure(bottle)
    }

    @Test func nonLinksInDosdevicesAreLeftAndReported() throws {
        let box = try WineSandbox()
        let (bottle, _) = try wineLikeBottle(box)
        let dos = bottle.url.appendingPathComponent("dosdevices")
        try box.dir(dos.appendingPathComponent("e:"))
        try "x".write(to: dos.appendingPathComponent("f:"), atomically: true, encoding: .utf8)
        let report = try BottleSecurity.secure(bottle)
        #expect(report.leftAlone == ["dosdevices/e:", "dosdevices/f:"])
        #expect(box.isDir(dos.appendingPathComponent("e:")))
        #expect(box.exists(dos.appendingPathComponent("f:")))
        #expect(!box.exists(dos.appendingPathComponent("z:")))
    }

    @Test(arguments: ["dosdevices", "drive_c", "drive_c/users", "drive_c/users/me"])
    func refusesWhenAFolderIsItselfALink(_ which: String) throws {
        let box = try WineSandbox()
        let (bottle, secret) = try wineLikeBottle(box)
        // An outside look-alike with things that must not be touched.
        let decoy = box.outside.appendingPathComponent("decoy", isDirectory: true)
        try box.dir(decoy.appendingPathComponent("users/me"))
        try box.dir(decoy.appendingPathComponent("me"))
        try box.link(decoy.appendingPathComponent("z:"), to: "/")
        try box.link(decoy.appendingPathComponent("Desktop"), to: box.outside.path)
        try box.link(decoy.appendingPathComponent("me/Desktop"), to: box.outside.path)
        try box.link(decoy.appendingPathComponent("users/me/Desktop"), to: box.outside.path)
        try box.link(decoy.appendingPathComponent("users/me/Music"), to: box.outside.path)

        let url = bottle.url.appendingPathComponent(which)
        try box.fm.removeItem(at: url)
        let source = which == "drive_c/users/me" ? decoy.appendingPathComponent("me")
            : which == "drive_c/users" ? decoy.appendingPathComponent("users")
            : decoy
        try box.link(url, to: source.path)
        #expect(throws: WineError.self) { try BottleSecurity.secure(bottle) }
        #expect(box.isLink(url))
        #expect(box.isLink(decoy.appendingPathComponent("z:")))
        #expect(box.isLink(decoy.appendingPathComponent("Desktop")))
        #expect(box.isLink(decoy.appendingPathComponent("me/Desktop")))
        #expect(box.isLink(decoy.appendingPathComponent("users/me/Desktop")))
        #expect(box.isLink(decoy.appendingPathComponent("users/me/Music")))
        #expect(box.text(secret) == "secret")
    }

    @Test func refusesABottleThatIsALink() throws {
        let box = try WineSandbox()
        let (real, secret) = try wineLikeBottle(box)
        let linked = Bottle(name: "l", url: box.root.appendingPathComponent("Bottles/l"))
        try box.link(linked.url, to: real.url.path)
        #expect(throws: WineError.notARealFolder("l")) { try BottleSecurity.secure(linked) }
        #expect(box.isLink(real.url.appendingPathComponent("dosdevices/z:")))
        #expect(box.text(secret) == "secret")
    }

    @Test func aLinkedUserFolderIsRefusedAndNeverEntered() throws {
        let box = try WineSandbox()
        let (bottle, _) = try wineLikeBottle(box)
        let other = box.outside.appendingPathComponent("home", isDirectory: true)
        try box.dir(other)
        try box.link(other.appendingPathComponent("Desktop"), to: box.outside.path)
        try box.link(bottle.url.appendingPathComponent("drive_c/users/mac"), to: other.path)
        #expect(throws: WineError.unsafeLink("drive_c/users/mac")) { try BottleSecurity.secure(bottle) }
        #expect(box.isLink(other.appendingPathComponent("Desktop")))
    }
}

@Suite struct BottleSecurityDepthTests {
    private func base(_ box: WineSandbox) throws -> Bottle {
        let bottle = try box.bottle()
        try BottleSecurity.seedPrivateLayout(bottle, userName: "me")
        return bottle
    }

    @Test func checksEveryDepthAndNeverEntersLinks() throws {
        let box = try WineSandbox()
        let bottle = try base(box)
        let me = bottle.url.appendingPathComponent("drive_c/users/me")
        try box.dir(me.appendingPathComponent("AppData/Roaming"))
        try box.dir(me.appendingPathComponent("AppData/Local/Temp"))
        try box.link(me.appendingPathComponent("AppData/Roaming/Evil"), to: box.outside.path)
        try box.link(me.appendingPathComponent("AppData/Local/Temp/Evil2"), to: "/dev/null")
        try box.link(me.appendingPathComponent("AppData/Roaming/Fine"), to: "..")
        // A link to an outside folder that has links of its own: replaced, never entered.
        let decoy = box.outside.appendingPathComponent("decoy")
        try box.dir(decoy)
        try box.link(decoy.appendingPathComponent("inner"), to: box.outside.path)
        try box.link(me.appendingPathComponent("Docs"), to: decoy.path)

        let report = try BottleSecurity.secure(bottle)
        for p in ["AppData/Roaming/Evil", "AppData/Local/Temp/Evil2", "Docs"] {
            #expect(box.isDir(me.appendingPathComponent(p)) && !box.isLink(me.appendingPathComponent(p)), "\(p)")
        }
        #expect(box.isLink(me.appendingPathComponent("AppData/Roaming/Fine")))
        #expect(report.replacedFolders.count == 3)
        #expect(box.isLink(decoy.appendingPathComponent("inner")))
    }

    @Test func linksDirectlyInDriveCAreOnlyReported() throws {
        let box = try WineSandbox()
        let bottle = try base(box)
        let drive = bottle.url.appendingPathComponent("drive_c")
        try box.link(drive.appendingPathComponent("Games"), to: box.outside.path)
        try box.link(drive.appendingPathComponent("Gone"), to: box.root.appendingPathComponent("nowhere").path)
        try box.link(drive.appendingPathComponent("Fine"), to: "users")
        let report = try BottleSecurity.secure(bottle)
        #expect(report.outsideLinks == ["drive_c/Games", "drive_c/Gone"])
        #expect(box.isLink(drive.appendingPathComponent("Games")) && box.isLink(drive.appendingPathComponent("Gone")))
    }

    @Test func cIsComparedByRealPath() throws {
        let box = try WineSandbox()
        let bottle = try base(box)
        let c = bottle.url.appendingPathComponent("dosdevices/c:")
        try box.link(bottle.url.appendingPathComponent("drive_c/x"), to: box.outside.path)
        try box.fm.removeItem(at: c)
        try box.link(c, to: "../drive_c/x/..")   // text says drive_c, real path is the folder above Outside
        #expect(throws: WineError.driveCDoesNotPointHome("../drive_c/x/..")) { try BottleSecurity.secure(bottle) }
        try box.fm.removeItem(at: c)
        try box.link(c, to: "../drive_c/./users/..")   // really drive_c
        try BottleSecurity.secure(bottle)
    }

    @Test func linksToASiblingBottleAreOutside() throws {
        let box = try WineSandbox()
        let bottle = try base(box)
        let sibling = try box.bottle("steam2")   // "steam" is a prefix of "steam2"
        try box.dir(sibling.url.appendingPathComponent("drive_c"))
        let keep = sibling.url.appendingPathComponent("keep.txt")
        try "keep".write(to: keep, atomically: true, encoding: .utf8)
        let me = bottle.url.appendingPathComponent("drive_c/users/me")
        try box.link(me.appendingPathComponent("Extra"), to: sibling.url.path)
        try box.link(me.appendingPathComponent("Extra2"), to: "../../../../steam2")
        try box.link(bottle.url.appendingPathComponent("dosdevices/z:"), to: sibling.url.path)
        try BottleSecurity.secure(bottle)
        #expect(box.isDir(me.appendingPathComponent("Extra")) && !box.isLink(me.appendingPathComponent("Extra")))
        #expect(box.isDir(me.appendingPathComponent("Extra2")) && !box.isLink(me.appendingPathComponent("Extra2")))
        #expect(!box.exists(bottle.url.appendingPathComponent("dosdevices/z:")))
        #expect(box.text(keep) == "keep")

        let c = bottle.url.appendingPathComponent("dosdevices/c:")
        try box.fm.removeItem(at: c)
        try box.link(c, to: "../../steam2/drive_c")
        #expect(throws: WineError.self) { try BottleSecurity.secure(bottle) }
    }
}

@Suite struct BottleSeedTests {
    @Test func createsTheLayout() throws {
        let box = try WineSandbox()
        let bottle = try box.bottle()
        try BottleSecurity.seedPrivateLayout(bottle, userName: "tester")
        let dos = bottle.url.appendingPathComponent("dosdevices")
        #expect(try box.fm.contentsOfDirectory(atPath: dos.path) == ["c:"])
        #expect(try box.fm.destinationOfSymbolicLink(atPath: dos.appendingPathComponent("c:").path) == "../drive_c")
        for name in ["Desktop", "Documents", "Downloads", "Music", "Pictures", "Videos"] {
            let url = bottle.url.appendingPathComponent("drive_c/users/tester/\(name)")
            #expect(box.isDir(url))
            #expect((try box.fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) == 0o700)
        }
        #expect(try BottleSecurity.secure(bottle) == SecurityReport())
    }

    @Test func neverAltersWhatExists() throws {
        let box = try WineSandbox()
        let bottle = try box.bottle()
        let home = bottle.url.appendingPathComponent("drive_c/users/tester")
        try box.dir(home.appendingPathComponent("Desktop"))
        try box.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.appendingPathComponent("Desktop").path)
        try "mine".write(to: home.appendingPathComponent("Desktop/f"), atomically: true, encoding: .utf8)
        try box.link(home.appendingPathComponent("Music"), to: box.outside.path)
        try box.dir(bottle.url.appendingPathComponent("dosdevices"))
        try box.link(bottle.url.appendingPathComponent("dosdevices/z:"), to: "/")
        try BottleSecurity.seedPrivateLayout(bottle, userName: "tester")
        #expect((try box.fm.attributesOfItem(atPath: home.appendingPathComponent("Desktop").path)[.posixPermissions] as? Int) == 0o755)
        #expect(box.text(home.appendingPathComponent("Desktop/f")) == "mine")
        #expect(box.isLink(home.appendingPathComponent("Music")))
        #expect(box.isLink(bottle.url.appendingPathComponent("dosdevices/z:")))
        #expect(box.isDir(home.appendingPathComponent("Videos")))
        #expect(try box.fm.contentsOfDirectory(atPath: box.outside.path).isEmpty)
    }

    @Test func refusesLinksAndBadNames() throws {
        let box = try WineSandbox()
        let bottle = try box.bottle()
        try box.dir(bottle.url.appendingPathComponent("drive_c"))
        try box.link(bottle.url.appendingPathComponent("drive_c/users"), to: box.outside.path)
        #expect(throws: WineError.unsafeLink("drive_c/users")) {
            try BottleSecurity.seedPrivateLayout(bottle, userName: "tester")
        }
        #expect(try box.fm.contentsOfDirectory(atPath: box.outside.path).isEmpty)
        let other = try box.bottle("other")
        for bad in ["", ".", "..", "a/b", "../x"] {
            #expect(throws: WineError.self) { try BottleSecurity.seedPrivateLayout(other, userName: bad) }
        }
        #expect(try box.fm.contentsOfDirectory(atPath: other.url.path).isEmpty)
    }
}
