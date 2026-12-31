import Llm

def ensure (cond : Bool) (msg : String) : IO Unit := do
  if !cond then
    throw <| IO.userError msg

def containsSubstr (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

def utf8Of (name : String) (bytes : ByteArray) : IO String := do
  match String.fromUTF8? bytes with
  | some text => pure text
  | none => throw <| IO.userError s!"{name}: fixture is not valid UTF-8"

def listNames (dir : System.FilePath) : IO (List String) := do
  let entries ← System.FilePath.readDir dir
  pure (entries.toList.map (fun entry => entry.fileName))

def pathOf (root : System.FilePath) (rel : String) : System.FilePath :=
  System.FilePath.mk (root.toString ++ "/" ++ rel)

def exactSet (label : String) (actual expected : List String) : IO Unit := do
  ensure (!expected.isEmpty) s!"{label}: expected name list is empty"
  ensure (actual.length == expected.length)
    s!"{label}: expected {expected.length} entries, found {actual.length}: {repr actual}"
  for name in expected do
    ensure (actual.contains name) s!"{label}: missing entry {name}"
  for name in actual do
    ensure (expected.contains name) s!"{label}: unexpected entry {name}"

def isAuthorityDelimiter (c : Char) : Bool :=
  c == '/' || c == '"' || c == '\\' || c == ' ' || c == '\n' || c == '\r' ||
    c == '\t' || c == ',' || c == '}' || c == ']' || c == ')' || c == '\'' ||
    c == '`' || c == '?' || c == '#'

def reservedHttpsPrefix (rest : String) : Bool :=
  let authority := "upstream.invalid"
  if !rest.startsWith authority then
    false
  else
    let remainder := (rest.drop authority.length).toString
    match remainder.toList with
    | [] => true
    | c :: _ => isAuthorityDelimiter c

def allHttpsReserved (text : String) : Bool :=
  match text.splitOn "https://" with
  | [] => true
  | _ :: rest => rest.all reservedHttpsPrefix

def expectedRequestNames : List String := [
  "text_stream.json",
  "finite_stream_false.json",
  "finite_stream_omitted.json",
  "unknown_inert_extensions.json",
  "escaped_duplicate_key.json",
  "duplicate_nested_key.json",
  "non_object_root.json",
  "routing_override.json",
  "privileged_mode.json",
  "trailing_whitespace.json",
  "utf8_extension.json"
]

def expectedResponseNames : List String := [
  "text_done.sse",
  "tool_call_deltas.sse",
  "reasoning.sse",
  "trailing_usage.sse",
  "usage_cache_reasoning.sse",
  "missing_usage_clean.sse",
  "usage_zeros.sse",
  "repeated_usage.sse",
  "truncated_no_done.sse",
  "provider_error.sse",
  "malformed_event.sse",
  "split_utf8.sse",
  "split_cr.sse",
  "split_lf.sse",
  "split_crlf.sse",
  "comments.sse",
  "multi_data.sse",
  "empty_records.sse"
]

def main : IO Unit := do
  let repoRoot ← IO.currentDir
  let fixtureDir := pathOf repoRoot "tests/fixtures"
  let requestDir := pathOf fixtureDir "requests"
  let responseDir := pathOf fixtureDir "responses"
  let requestNames ← listNames requestDir
  let responseNames ← listNames responseDir
  exactSet "requests" requestNames expectedRequestNames
  exactSet "responses" responseNames expectedResponseNames

  let readmeBytes ← IO.FS.readBinFile (pathOf fixtureDir "README.md")
  ensure (!readmeBytes.isEmpty) "README.md is empty"
  let readme ← utf8Of "README.md" readmeBytes
  for phrase in [
      "hand-written synthetic",
      "not captured exchanges",
      "no proprietary material",
      "scidonia/sc-omp-proxy",
      "773b3b1e43286821c738c3d7aa39d7a8e8ea8ec5",
      "https://upstream.invalid",
      "deepseek-chat",
      "deepseek-reasoner",
      "chatcmpl-syn-"] do
    ensure (containsSubstr readme phrase) s!"README.md: missing provenance phrase {phrase}"

  ensure (allHttpsReserved "https://upstream.invalid")
    "https detector control failed on reserved origin https://upstream.invalid"
  ensure (allHttpsReserved "https://upstream.invalid\"/chat/completions")
    "https detector control failed on reserved origin with path delimiter"
  ensure (!allHttpsReserved "https://upstream.invalid.evil")
    "https detector control failed to reject suffix host https://upstream.invalid.evil"
  ensure (!allHttpsReserved "https://upstream.invalid@evil.com")
    "https detector control failed to reject userinfo https://upstream.invalid@evil.com"
  ensure (!allHttpsReserved "https://api.deepseek.com")
    "https detector control failed to reject provider host https://api.deepseek.com"

  let forbiddenTokens := ["Bearer ", "sk-", "api.deepseek.com"]
  let detectorControl := "Authorization: Bearer sk-synthetic-probe api.deepseek.com"
  for token in forbiddenTokens do
    ensure (containsSubstr detectorControl token)
      s!"forbidden token detector control failed for {token}"

  let loadAll (sub : String) (names : List String) : IO (List (String × String)) := do
    names.mapM (fun name => do
      let bytes ← IO.FS.readBinFile (pathOf fixtureDir (sub ++ "/" ++ name))
      ensure (!bytes.isEmpty) s!"{sub}/{name}: fixture is empty"
      let text ← utf8Of s!"{sub}/{name}" bytes
      for token in forbiddenTokens do
        ensure (!containsSubstr text token)
          s!"{sub}/{name}: contains forbidden fixture token {token}"
      ensure (!containsSubstr text "http://") s!"{sub}/{name}: contains http://"
      ensure (allHttpsReserved text)
        s!"{sub}/{name}: contains an https:// destination other than https://upstream.invalid"
      pure (name, text))
  let requestTexts ← loadAll "requests" expectedRequestNames
  let responseTexts ← loadAll "responses" expectedResponseNames

  for (name, text) in responseTexts do
    ensure (containsSubstr text "chatcmpl-syn-")
      s!"responses/{name}: missing synthetic response identifier prefix"
  for (name, text) in requestTexts do
    if name == "non_object_root.json" then
      ensure (text.startsWith "[")
        s!"requests/{name}: non-object root does not start with ["
    else do
      ensure (containsSubstr text "deepseek-chat" || containsSubstr text "deepseek-reasoner")
        s!"requests/{name}: does not name a synthetic model"

  let routing ← match requestTexts.find? (fun entry => entry.1 == "routing_override.json") with
    | some entry => pure entry.2
    | none => throw <| IO.userError "routing_override.json: not loaded"
  ensure (containsSubstr routing "\"base_url\":\"https://upstream.invalid\"")
    "routing_override.json: missing exact reserved base_url destination"

  IO.println "C9a: PASS"
