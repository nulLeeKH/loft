import Foundation
import Testing
@testable import LOFTCore

struct SMBAddressTests {
    @Test func aPastedSMBURLSplitsIntoHostAndFolder() {
        let address = SMBAddress(address: "smb://nas.local/personal")
        #expect(address.host == "nas.local")
        #expect(address.folder == "personal")
        #expect(address.port == nil)
        #expect(address.endpoint == SMBEndpoint(host: "nas.local", shareRoot: "personal"))
    }

    @Test func anExplicitFolderWinsOverThePastedOne() {
        #expect(SMBAddress(address: "smb://nas.local/personal", folder: "/home/photos/").folder == "home/photos")
    }

    @Test(arguments: [
        ("nas.local", "nas.local", Int?.none, ""),
        ("  nas.local  ", "nas.local", nil, ""),
        ("nas.local:4450", "nas.local", 4450, ""),
        ("nas.local:445", "nas.local", nil, ""),
        ("smb://someone@nas.local:4450/home//photos/", "nas.local", 4450, "home/photos"),
        ("\\\\nas.local\\personal", "nas.local", nil, "personal"),
        ("cifs://192.168.1.10/data", "192.168.1.10", nil, "data"),
        ("smb://[fe80::1]:4450/x", "fe80::1", 4450, "x"),
        ("smb://nas.local/My%20Files", "nas.local", nil, "My Files"),
    ])
    func addressesParse(text: String, host: String, port: Int?, folder: String) {
        let address = SMBAddress(address: text)
        #expect(address.host == host)
        #expect(address.port == port)
        #expect(address.folder == folder)
    }

    @Test func anEmptyFolderMeansTheWholeServer() {
        let endpoint = SMBAddress(address: "nas.local").endpoint
        #expect(endpoint.shareRoot.isEmpty)
        #expect(endpoint.effectivePort == 445)
    }

    @Test func theAddressTextShowsOnlyANonDefaultPort() {
        #expect(SMBAddress(host: "nas.local").addressText == "nas.local")
        #expect(SMBAddress(host: "nas.local", port: 4450).addressText == "nas.local:4450")
        #expect(SMBAddress(host: "fe80::1", port: 4450).addressText == "[fe80::1]:4450")
    }

    @Test func endpointsSavedWithoutAPortStillDecode() throws {
        let legacy = Data(#"{"host":"nas.local","shareRoot":"home"}"#.utf8)
        let endpoint = try JSONDecoder().decode(SMBEndpoint.self, from: legacy)
        #expect(endpoint == SMBEndpoint(host: "nas.local", shareRoot: "home"))
        #expect(endpoint.port == nil)
    }
}

struct WebDAVAddressTests {
    @Test func httpsIsTheDefault() {
        let address = WebDAVAddress(address: "nas.example.com:5006")
        #expect(address.scheme == .https)
        #expect(address.url?.absoluteString == "https://nas.example.com:5006/")
    }

    @Test func httpIsAllowedWhenChosen() {
        let address = WebDAVAddress(scheme: .http, address: "nas.example.com:5005", folder: "dav")
        #expect(address.url?.absoluteString == "http://nas.example.com:5005/dav")
    }

    @Test func aFolderJoinsTheURLPath() {
        #expect(WebDAVAddress(address: "nas.example.com", folder: "/home/photos/").url?.absoluteString == "https://nas.example.com/home/photos")
        #expect(WebDAVAddress(address: "nas.example.com", folder: "My Files").url?.absoluteString == "https://nas.example.com/My%20Files")
    }

    @Test func aPastedURLNeverDoublesTheScheme() {
        let address = WebDAVAddress(scheme: .https, address: "https://nas.example.com:5006/dav")
        #expect(address.scheme == .https)
        #expect(address.authority == "nas.example.com:5006")
        #expect(address.folder == "dav")
        #expect(address.url?.absoluteString == "https://nas.example.com:5006/dav")
    }

    @Test func aPastedSchemeOverridesThePicker() {
        #expect(WebDAVAddress(scheme: .https, address: "http://nas.local:5005").scheme == .http)
        #expect(WebDAVAddress(scheme: .http, address: "HTTPS://nas.local").scheme == .https)
    }

    @Test func aPastedPathAndAFolderBothCount() {
        #expect(WebDAVAddress(address: "https://nas.example.com/dav", folder: "photos").folder == "dav/photos")
    }

    @Test(arguments: ["", "  ", "nas example.com", "https://", "https:///dav"])
    func unusableAddressesHaveNoURL(text: String) {
        #expect(WebDAVAddress(address: text).url == nil)
    }

    @Test func storedURLsSplitBackIntoTheirParts() {
        let endpoint = WebDAVEndpoint(url: URL(string: "http://nas.example.com:5005/dav/")!, vendor: "other")
        #expect(endpoint.address == WebDAVAddress(scheme: .http, authority: "nas.example.com:5005", folder: "dav"))
        let root = WebDAVEndpoint(url: URL(string: "https://nas.example.org:5006/")!, vendor: "other")
        #expect(root.address == WebDAVAddress(scheme: .https, authority: "nas.example.org:5006", folder: ""))
        #expect(WebDAVEndpoint(address: root.address, vendor: "other") == root)
    }
}
