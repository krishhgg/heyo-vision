import Foundation

/// Builds the HTTP requests a model provider receives.
///
/// This target is the only one allowed to use the network. The provider protocol and its
/// first adapter arrive with the model client work in section 3 of the plan.
public enum ProviderRequest {
  /// A POST request that carries a JSON body.
  public static func json(to url: URL, body: Data) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    return request
  }
}
