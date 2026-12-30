import Foundation

/// The user's account on this Mac. Only an administrator's password lets Yawn keep the Mac awake.
enum Account {
    static let isAdmin: Bool = {
        guard let user = getpwuid(getuid()) else { return true }
        var count: Int32 = 64
        var groups = [Int32](repeating: 0, count: Int(count))
        while getgrouplist(user.pointee.pw_name, Int32(bitPattern: user.pointee.pw_gid), &groups, &count) < 0 {
            guard groups.count < 4096 else { return true }
            groups = .init(repeating: 0, count: groups.count * 2)
            count = Int32(groups.count)
        }
        return groups.prefix(Int(count)).contains(80)       // "admin", on every Mac
    }()

    /// What setup, the menu and the pop-up say about the password.
    ///
    /// Setup also says what the password is for, because the password window of macOS 27 leaves out Yawn's own words
    /// about that (seen on 27.0.1). For an update of the helper, the title says it.
    static func setup(isAdmin: Bool = isAdmin, isUpdate: Bool = false) -> String {
        (isUpdate ? "" : "This installs a helper with administrator rights. ")
            + (isAdmin ? "macOS asks for your Mac password, and Yawn never sees it."
                : "An administrator of this Mac has to enter their password. Yawn never sees it.")
    }
    static func menu(isAdmin: Bool = isAdmin) -> String {
        isAdmin ? "It needs your Mac password first." : "An administrator has to enter their password first."
    }
    static func popUp(isAdmin: Bool = isAdmin) -> String {
        isAdmin ? "Yawn needs your Mac password to keep your Mac awake" : "Yawn needs an administrator’s password to keep your Mac awake"
    }

    /// Only if `macOSWarnsAboutYawn`.
    static let warning = "macOS will say that Apple couldn’t check Yawn for malware, because Yawn has no paid developer account."
    /// What will run with administrator rights, for whoever wants to check it.
    static let helperCode = URL(string: "https://github.com/starlit-sh/yawn/tree/main/Sources/YawnHelper")!
}
