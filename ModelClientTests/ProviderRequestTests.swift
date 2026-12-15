import Foundation
import Testing

@testable import ModelClient

struct ProviderRequestTests {
  @Test func buildsJSONPost() throws {
    let url = try #require(URL(string: "https://example.com/v1/messages"))
    let request = ProviderRequest.json(to: url, body: Data("{}".utf8))
    #expect(request.url == url)
    #expect(request.httpMethod == "POST")
    #expect(request.httpBody == Data("{}".utf8))
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
  }
}
