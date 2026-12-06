import XCTest
@testable import NetDoctorCore

final class CommandRunnerTests: XCTestCase {
    func testProcessRunnerReturnsOutputWithoutWaitingForTimeout() async {
        let output = await ProcessCommandRunner().run(
            "/usr/bin/printf",
            arguments: ["netdoctor"],
            timeout: 5
        )
        XCTAssertTrue(output.succeeded)
        XCTAssertEqual(output.stdout, "netdoctor")
        XCTAssertLessThan(output.durationMilliseconds, 2_000)
    }

    func testProcessRunnerTimesOutHungCommand() async {
        let output = await ProcessCommandRunner().run(
            "/bin/sleep",
            arguments: ["5"],
            timeout: 0.1
        )
        XCTAssertTrue(output.timedOut)
        XCTAssertEqual(output.exitCode, 124)
    }
}
