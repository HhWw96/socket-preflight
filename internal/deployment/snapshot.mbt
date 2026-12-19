///|
pub let supported_roots : Array[String] = [
  "etc/systemd/system", "run/systemd/system", "usr/local/lib/systemd/system", "usr/lib/systemd/system",
]

///|
pub let other_roots : Array[String] = [
  "etc/systemd/system.control", "run/systemd/system.control", "run/systemd/transient",
  "run/systemd/generator.early", "etc/systemd/system.attached", "run/systemd/system.attached",
  "run/systemd/generator", "lib/systemd/system", "run/systemd/generator.late",
]

///|
pub type Probe = (String, String) -> FixedArray[String]

///|
priv struct Budget {
  resolve : (String, String) -> Result[Probe, String]
  mut remaining : Int32
}

///|
fn path_issue(
  path : String,
  kind : String,
  context : String,
) -> @preflight.Issue {
  let source = Some(@preflight.file_source(path))
  match kind {
    "link" =>
      @preflight.uncovered(
        "symlink", "Symbolic links, aliases and linked masks are outside this version.",
        source,
      )
    "directory" | "file" | "missing" | "not_directory" | "other" =>
      @preflight.input_issue(
        "unexpected_file_type",
        "Cannot read \{context} as expected (\{kind}).",
        source,
      )
    _ =>
      @preflight.input_issue(kind, "Cannot read \{context} (\{kind}).", source)
  }
}

///|
fn search_drop_ins(
  snapshot : Probe,
  directory : String,
  drop_ins : Array[@preflight.DropIn],
  issues : Array[@preflight.Issue],
) -> Unit {
  let contents = snapshot(directory, "list")
  match contents[0] {
    "missing" => ()
    "listed" =>
      for name in contents[1:] {
        let drop_path = directory + "/" + name
        if @preflight.supported_drop_in_name(name) {
          drop_ins.push({ basename: name, path: drop_path, })
        } else {
          issues.push(
            @preflight.uncovered(
              "unsupported_filename",
              "Use conventional ASCII drop-in filenames.",
              Some(@preflight.file_source(drop_path)),
            ),
          )
        }
      }
    kind => issues.push(path_issue(directory, kind, "the drop-in directory"))
  }
}

///|
fn detect_extra_dir(
  snapshot : Probe,
  path : String,
  issues : Array[@preflight.Issue],
) -> Unit {
  let result = snapshot(path, "list")
  if result[0] == "missing" || (result[0] == "listed" && result.length() == 1) {
    return
  }
  issues.push(
    @preflight.uncovered(
      "unsupported_unit_path",
      "An applicable drop-in directory is outside the supported search paths.",
      Some(@preflight.file_source(path)),
    ),
  )
}

///|
fn load_unit(
  snapshot : Probe,
  name : String,
  budget : Budget,
) -> @preflight.UnitInput {
  let issues : Array[@preflight.Issue] = []
  let inherited = @preflight.inherited_drop_in_dirs(name)
  let layers = supported_roots.map(layer => {
    let path = layer + "/" + name
    let fragment = if snapshot(path, "kind")[0] == "missing" {
      None
    } else {
      Some(path)
    }
    let drop_ins : Array[@preflight.DropIn] = []
    search_drop_ins(snapshot, path + ".d", drop_ins, issues)
    // Within a load path, walk from the full name to the shortest prefix.
    for i = inherited.length() - 1; i > 0; i = i - 1 {
      search_drop_ins(snapshot, layer + "/" + inherited[i], drop_ins, issues)
    }
    @preflight.Layer::{ fragment, drop_ins, }
  })
  // systemd searches type-wide directories after all unit-specific paths.
  for layer in supported_roots {
    let drop_ins : Array[@preflight.DropIn] = []
    search_drop_ins(snapshot, layer + "/" + inherited[0], drop_ins, issues)
    layers.push({ fragment: None, drop_ins, })
  }
  let plan = @preflight.select_files(layers)
  for layer in other_roots {
    let path = layer + "/" + name
    if snapshot(path, "kind")[0] != "missing" {
      issues.push(
        @preflight.uncovered(
          "unsupported_unit_path",
          "A relevant file may exist in an unmodeled unit search path.",
          Some(@preflight.file_source(path)),
        ),
      )
    }
    detect_extra_dir(snapshot, path + ".d", issues)
    for dir in inherited {
      detect_extra_dir(snapshot, layer + "/" + dir, issues)
    }
  }
  let files : Array[@preflight.FileText] = []
  if issues.is_empty() && plan.fragment is Some(fragment) {
    let paths = [fragment]
    for path in plan.drop_ins {
      paths.push(path)
    }
    for path in paths {
      let reply = snapshot(path, "read")
      if reply[0] != "read" {
        issues.push(path_issue(path, reply[0], "the selected unit file"))
        break
      }
      let content = reply[1]
      budget.remaining -= content.length()
      if budget.remaining < 0 {
        issues.push(
          @preflight.input_issue(
            "input_too_large",
            "Selected configuration exceeds 4 Mi characters.",
            Some(@preflight.file_source(path)),
          ),
        )
        break
      }
      files.push({ path, text: content, })
    }
  }
  { name, plan, files, discovery_issues: issues, }
}

///|
pub fn snapshot(
  reader : Probe,
  units : Array[String],
) -> Result[Array[@preflight.UnitInput], String] {
  let kind = reader("", "kind")[0]
  if kind != "directory" {
    return Err("Snapshot root must be a readable directory (\{kind}).")
  }
  let budget : Budget = {
    remaining: 4 * 1024 * 1024,
    resolve: (_, _) => Ok(reader),
  }
  Ok(units.map(name => load_unit(reader, name, budget)))
}
