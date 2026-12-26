import XCTest
@testable import NetDoctorCore

final class ParsersTests: XCTestCase {
    func testInfoStatusIsDistinctFromWarning() {
        XCTAssertNotEqual(CheckStatus.info, CheckStatus.warning)
    }

    func testEffectiveDNSFromScutilAndDigQueryTime() {
        let scutil = """
        resolver #1
          nameserver[0] : 192.168.0.1
          if_index : 11 (en0)
        """
        XCTAssertEqual(NetworkParsing.effectiveDNSServers(scutil), ["192.168.0.1"])
        XCTAssertEqual(
            NetworkParsing.digQueryMilliseconds(";; Query time: 17 msec\n;; SERVER: 1.1.1.1#53"),
            17
        )
    }

    func testDNSMedian() {
        XCTAssertEqual(NetworkParsing.median([4, 2, 8]), 4)
        XCTAssertEqual(NetworkParsing.median([4, 2, 8, 6]), 5)
        XCTAssertNil(NetworkParsing.median([]))
    }

    func testHTTPServerRejectionIsInfoAndNotRepairTarget() {
        let result = NetworkParsing.classifyHTTP(commandSucceeded: true, statusCode: 501)
        XCTAssertEqual(result.status, .info)
        XCTAssertEqual(result.code, "https-server-rejected-request")
        XCTAssertFalse(result.isRepairTarget)
    }

    func testHTTPSuccessAndTransportFailureClassification() {
        XCTAssertEqual(
            NetworkParsing.classifyHTTP(commandSucceeded: true, statusCode: 206).status,
            .ok
        )
        let failure = NetworkParsing.classifyHTTP(commandSucceeded: false, statusCode: 0)
        XCTAssertEqual(failure.status, .error)
        XCTAssertEqual(failure.code, "https-failed")
        XCTAssertTrue(failure.isRepairTarget)
    }

    func testHardwarePortsAndServiceOrder() {
        let hardware = """
        Hardware Port: Wi-Fi
        Device: en0
        Ethernet Address: aa:bb

        Hardware Port: Ethernet Adapter
        Device: en7
        Ethernet Address: cc:dd
        """
        let ports = NetworkParsing.hardwarePorts(hardware)
        XCTAssertEqual(ports["en0"], "Wi-Fi")
        XCTAssertEqual(ports["en7"], "Ethernet Adapter")

        let order = """
        (1) AX88179A
        (Hardware Port: AX88179A, Device: en7)

        (5) Wi-Fi
        (Hardware Port: Wi-Fi, Device: en0)
        """
        let services = NetworkParsing.serviceOrder(order)
        XCTAssertEqual(services.count, 2)
        XCTAssertEqual(services[0].service, "AX88179A")
        XCTAssertEqual(services[0].device, "en7")
        XCTAssertEqual(services[1].service, "Wi-Fi")
    }

    func testConfigMethodDistinguishesManualFromDHCP() {
        let manual = """
        IPv4 : <array> {
          0 : <dictionary> {
            Addresses : <array> { 0 : 192.168.1.20 }
            ConfigMethod : Manual
          }
        }
        """
        let dhcp = """
        IPv4 : <array> {
          0 : <dictionary> {
            ConfigMethod : DHCP
            DHCP : <dictionary> {
              State : BOUND
            }
          }
        }
        """
        XCTAssertEqual(NetworkParsing.configMethod(from: manual), "Manual")
        XCTAssertEqual(NetworkParsing.configMethod(from: dhcp), "DHCP")
        XCTAssertEqual(NetworkParsing.dhcpState(from: dhcp), "BOUND")
        XCTAssertNil(NetworkParsing.dhcpState(from: manual))
    }

    func testDNSAndProxyParsing() {
        XCTAssertEqual(NetworkParsing.dnsServers("192.168.0.1\n1.1.1.1\n"), ["192.168.0.1", "1.1.1.1"])
        XCTAssertEqual(NetworkParsing.dnsServers("There aren't any DNS Servers set on Wi-Fi."), [])

        let proxy = """
        Enabled: Yes
        Server: 127.0.0.1
        Port: 7890
        Authenticated Proxy Enabled: 0
        """
        let parsed = NetworkParsing.proxy(proxy)
        XCTAssertTrue(parsed.enabled)
        XCTAssertEqual(parsed.server, "127.0.0.1")
        XCTAssertEqual(parsed.port, 7890)
        XCTAssertFalse(parsed.authenticated)
    }

    func testRouteAndPingParsing() {
        let route = """
           route to: default
        destination: default
            gateway: 192.168.0.1
          interface: en0
        """
        let parsed = NetworkParsing.defaultRoute(route)
        XCTAssertEqual(parsed.gateway, "192.168.0.1")
        XCTAssertEqual(parsed.interface, "en0")

        let ping = "3 packets transmitted, 3 packets received, 0.0% packet loss\nround-trip min/avg/max/stddev = 1.000/2.500/4.000/1.000 ms"
        XCTAssertEqual(NetworkParsing.pingLoss(ping), 0)
        XCTAssertEqual(NetworkParsing.pingAverage(ping), 2.5)
    }

    func testGetInfoDoesNotTreatNullMACAsAddress() {
        let parsed = NetworkParsing.getInfo(
            """
            DHCP Configuration
            IPv6: Automatic
            IPv6 IP address: none
            Ethernet Address: (null)
            """
        )
        XCTAssertNil(parsed.ip)
        XCTAssertNil(parsed.mac)
    }

    func testInterfaceMACAddressFallback() {
        let output = """
        en0: flags=8863<UP,BROADCAST,SMART,RUNNING>
            ether 8a:77:78:3a:fe:d9
            inet 192.168.0.138 netmask 0xffffff00
        """
        XCTAssertEqual(NetworkParsing.interfaceMACAddress(output), "8a:77:78:3a:fe:d9")
    }

    func testSSIDFilteringRejectsURLsAndGenericLabels() {
        XCTAssertTrue(WiFiSSIDReader.isValidSSIDForTesting("HomeWiFi"))
        XCTAssertFalse(WiFiSSIDReader.isValidSSIDForTesting("https://example.com"))
        XCTAssertFalse(WiFiSSIDReader.isValidSSIDForTesting("Wi-Fi"))
        XCTAssertFalse(WiFiSSIDReader.isValidSSIDForTesting("Current Network Information"))
        XCTAssertFalse(WiFiSSIDReader.isValidSSIDForTesting("en0"))
        XCTAssertFalse(WiFiSSIDReader.isValidSSIDForTesting("awdl0"))
        XCTAssertFalse(WiFiSSIDReader.isValidSSIDForTesting("<redacted>"))
    }

    func testSHA256IsStable() {
        XCTAssertEqual(
            NetworkParsing.sha256("hello"),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        )
    }

    func testIPv4DefaultRouteInterfacesSkipsTunnelAndIPv6() {
        let output = """
        Routing tables

        Internet:
        Destination        Gateway            Flags               Netif Expire
        default            link#21            UCSg                utun6
        default            192.168.1.1        UGScIg                en0
        10.0.0.0/8         100.100.100.100    UGSc                  utun2

        Internet6:
        Destination                             Gateway                         Flags               Netif Expire
        default                                 fe80::%utun0                    UGcIg               utun0
        """
        XCTAssertEqual(NetworkParsing.ipv4DefaultRouteInterfaces(output), ["en0"])
    }
}
