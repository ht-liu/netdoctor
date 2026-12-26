import XCTest
@testable import NetDoctorCore

private final class CollectorFixtureRunner: CommandRunning, @unchecked Sendable {
    var outputs: [String: CommandOutput] = [:]

    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async -> CommandOutput {
        let key = ([executable] + arguments).joined(separator: " ")
        return outputs[key] ?? CommandOutput(stdout: "", stderr: "", exitCode: 0)
    }
}

final class SystemNetworkCollectorTests: XCTestCase {
    func testCaptureDNSConfigurationUsesPhysicalServiceWhenVPNOwnsDefaultRoute() async {
        let runner = CollectorFixtureRunner()
        runner.outputs["/usr/sbin/networksetup -listnetworkserviceorder"] = CommandOutput(
            stdout: """
            (1) AX88179A
            (Hardware Port: AX88179A, Device: en7)

            (5) Wi-Fi
            (Hardware Port: Wi-Fi, Device: en0)
            """,
            stderr: "",
            exitCode: 0
        )
        runner.outputs["/sbin/route -n get default"] = CommandOutput(
            stdout: """
               route to: default
            destination: default
                   mask: default
                interface: utun6
            """,
            stderr: "",
            exitCode: 0
        )
        runner.outputs["/usr/sbin/netstat -rn -f inet"] = CommandOutput(
            stdout: """
            Internet:
            Destination        Gateway            Flags               Netif Expire
            default            link#21            UCSg                utun6
            default            192.168.1.1        UGScIg                en0
            """,
            stderr: "",
            exitCode: 0
        )
        runner.outputs["/usr/sbin/networksetup -getinfo AX88179A"] = CommandOutput(
            stdout: "IP address: none\n",
            stderr: "",
            exitCode: 0
        )
        runner.outputs["/usr/sbin/networksetup -getinfo Wi-Fi"] = CommandOutput(
            stdout: "IP address: 192.168.1.27\nSubnet mask: 255.255.255.0\nRouter: 192.168.1.1\n",
            stderr: "",
            exitCode: 0
        )
        runner.outputs["/usr/sbin/networksetup -getdnsservers Wi-Fi"] = CommandOutput(
            stdout: "119.29.29.29\n182.254.116.116\n",
            stderr: "",
            exitCode: 0
        )
        runner.outputs["/usr/sbin/scutil --dns"] = CommandOutput(
            stdout: "nameserver[0] : 119.29.29.29\nnameserver[1] : 182.254.116.116\n",
            stderr: "",
            exitCode: 0
        )

        let configuration = await SystemNetworkCollector(runner: runner).captureDNSConfiguration()
        XCTAssertEqual(configuration?.service, "Wi-Fi")
        XCTAssertEqual(configuration?.servers, ["119.29.29.29", "182.254.116.116"])
        XCTAssertFalse(configuration?.isAutomatic ?? true)
    }
}
