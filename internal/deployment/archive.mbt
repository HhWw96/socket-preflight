///|
/// ZIPs are inspected in memory. File names never pass through host path lookup.
pub fn safe_path(path : String) -> Bool {
  let parts = path.split("/").collect()
  if path.length() > 1024 || parts.length() > 32 {
    return false
  }
  for part in parts {
    if part.is_empty() ||
      part.length() > 255 ||
      part.has_suffix(".") ||
      part.has_suffix(" ") {
      return false
    }
    for c in part {
      if !((c >= 'A' && c <= 'Z') ||
        (c >= 'a' && c <= 'z') ||
        (c >= '0' && c <= '9') ||
        "_.+@ -".contains(c.to_string())) {
        return false
      }
    }
    let base = part.split(".").collect()[0].trim().to_owned().to_upper()
    if ["CON", "NUL", "AUX", "PRN"].contains(base) ||
      (
        base.length() == 4 &&
        (base.has_prefix("COM") || base.has_prefix("LPT")) &&
        base[3] >= 48 &&
        base[3] <= 57
      ) {
      return false
    }
  }
  true
}

///|
priv struct Index {
  files : Map[String, Bytes]
  folders : Map[String, Array[String]]
}

///|
fn index(bytes : Bytes) -> Index raise {
  let archive = @zip.read_all(
    bytes[:],
    limits=@zip.ReadLimits(
      max_package_bytes=33554432,
      max_entries=4096,
      max_entry_uncompressed_bytes=67108864,
      max_total_uncompressed_bytes=67108864,
    ),
  )
  let tree : Index = { files: Map([]), folders: Map([("", [])]), }
  let canonical : Map[String, (String, Bool)] = Map([])
  let explicit : Map[String, Bool] = Map([])
  for entry in archive.entries() {
    let name = entry.name()
    let folder = name.has_suffix("/")
    let key = if folder { name[:name.length() - 1].to_owned() } else { name }
    let attrs = entry.external_attributes().reinterpret_as_int()
    let kind = (attrs >> 16) & 0xf000
    if !safe_path(key) ||
      (attrs & 0x400) != 0 ||
      (kind != 0 && kind != (if folder { 0x4000 } else { 0x8000 })) ||
      (folder && entry.data().length() != 0) {
      fail("Unsupported ZIP entry: \{name}")
    }
    if explicit.contains(key) {
      fail("Duplicate ZIP entry: \{key}")
    }
    explicit[key] = true
    let mut parent = ""
    for part in key.split("/") {
      let path = if parent == "" {
        part.to_owned()
      } else {
        parent + "/" + part.to_owned()
      }
      let dir = folder || path != key
      let folded = path.to_lower()
      match canonical.get(folded) {
        Some(previous) =>
          if previous != (path, dir) {
            fail("Case or type collision: \{path}")
          }
        None => {
          canonical[folded] = (path, dir)
          tree.folders[parent].push(part.to_owned())
          if dir {
            tree.folders[path] = []
          }
        }
      }
      parent = path
    }
    if !folder {
      tree.files[key] = entry.data().to_owned()
    }
  }
  tree
}

///|
fn Index::lookup(
  self : Index,
  path : String,
  op : String,
) -> FixedArray[String] {
  if self.files.get(path) is Some(data) {
    if op != "read" {
      return ["file"]
    }
    if data.length() > 262144 {
      return ["file_too_large"]
    }
    let text = @utf8.decode(data[:], ignore_bom=false) catch {
      _ => return ["invalid_utf8"]
    }
    return ["read", text]
  }
  if self.folders.get(path) is Some(names) {
    if op != "list" {
      return ["directory"]
    }
    let found = names.filter(n => !n.has_prefix(".") && n.has_suffix(".conf"))
    if found.length() > 128 {
      return ["too_many_drop_ins"]
    }
    found.sort()
    return FixedArray::makei(found.length() + 1, i => {
      if i == 0 {
        "listed"
      } else {
        found[i - 1]
      }
    })
  }
  let mut parent = ""
  for part in path.split("/") {
    parent = if parent == "" {
      part.to_owned()
    } else {
      parent + "/" + part.to_owned()
    }
    if self.files.contains(parent) {
      return ["not_directory"]
    }
    if !self.folders.contains(parent) {
      return ["missing"]
    }
  }
  ["missing"]
}

///|
pub fn unpack(bytes : Bytes) -> LoadedRollout raise {
  let tree = index(bytes)
  guard tree.files.get("plan.json") is Some(data) && data.length() <= 262144 else {
    fail("Missing or oversized plan.json")
  }
  let text = @utf8.decode(data[:], ignore_bom=false)
  let loaded = decode_plan(text, fn(label, root) {
    let base = if root == "." { "" } else { root }
    guard tree.folders.contains(base) && !root.is_empty() else {
      return Err("\{label}: unknown stage root \{root}")
    }
    Ok((path, op) => {
      tree.lookup(if base == "" { path } else { base + "/" + path }, op)
    })
  })
  match loaded {
    Ok(value) => value
    Err(message) => fail(message)
  }
}

///|
/// Registry and RC1 both support add. RC1 also provides the newer insert name.
#warnings("-20")
pub fn store_entry(zip : @zip.Archive, name : String, data : BytesView) -> Unit {
  zip.add(name, data, compression=Store)
}
