import Http
import Http.Server

namespace HandoffExperiment

namespace Upstream

/-- An in-process upstream response: a valid streaming head with only a content-type field, plus
the deterministic body chunks a producer writes. No network or external service is involved. -/
structure Stub where
  /-- The streaming response head, status 200 with a content-type field only. -/
  head : Http.Server.StreamingResponseHead
  /-- The deterministic chunk pieces. -/
  chunks : Array ByteArray

/-- Build the stub upstream response: status 200, one `Content-Type` field, and no
`Content-Length` or `Transfer-Encoding` field, so the server chooses chunked framing. -/
def Stub.make (contentType : String := "text/plain; charset=utf-8")
    (chunks : Array ByteArray := #["alpha".toUTF8, "beta".toUTF8]) : IO Stub := do
  match Http.Header.of? "Content-Type" contentType with
  | .ok header =>
      pure
        { head :=
            { version := Http.Version.http11
              status := { code := 200 }
              headers := #[header] }
          chunks := chunks }
  | .error error =>
      throw (.userError
        s!"invalid content-type header for the stub upstream: {reprStr error}")

end Upstream

end HandoffExperiment
