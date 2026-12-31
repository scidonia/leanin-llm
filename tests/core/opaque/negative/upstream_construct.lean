-- expect: structure
import Llm

def probe : Llm.Request.UpstreamRequest :=
  { methodValue := "POST"
    originValue := "https://api.deepseek.com"
    pathValue := "/chat/completions"
    queryValue := none
    headersValue := []
    bodyValue := ByteArray.empty }
