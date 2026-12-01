// The one type of ServerKindDetection that the detection script's parser names.
// The real file reads the Host over SSH and pulls in the transport, which these tool
// tests do not compile. The cases match ServerKindDetection.CmuxFinding.
struct ServerKindDetection {
    enum CmuxFinding: Equatable, Sendable {
        case running, notRunning, absent
        case unavailable(String)
    }
}
