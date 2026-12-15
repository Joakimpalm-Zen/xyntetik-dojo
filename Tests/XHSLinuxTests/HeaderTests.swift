import Testing
@testable import XHSLinux

@MainActor
@Test func workerBadgeUsesTheSameWarningToneAsUnrestricted() {
    let coral = "<span foreground=\"#8C3A21\">"
    #expect(LinuxModel.permissionBadge(.deshi, unrestricted: false, unattended: true) == coral + "unattended</span>")
    #expect(LinuxModel.permissionBadge(.deshi, unrestricted: true, unattended: false) == coral + "unrestricted</span>")
    #expect(LinuxModel.permissionBadge(.deshi, unrestricted: false, unattended: false) == nil)
}
