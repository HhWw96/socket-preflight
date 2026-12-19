///|
fn load_plan_stage(
  label : String,
  json : Json?,
  budget : Budget,
  expected_fields~ : Int32 = 2,
) -> Result[Array[@preflight.UnitInput], String] {
  guard json is Some(Object(fields)) &&
    fields.length() == expected_fields &&
    fields.get("root") is Some(String(root)) &&
    !root.is_empty() &&
    fields.get("units") is Some(Array(names)) &&
    names.length() <= @preflight.max_units else {
    return Err(
      "\{label} requires root and a list of at most \{@preflight.max_units} units.",
    )
  }
  let units = []
  let seen : Map[String, Bool] = Map([])
  for value in names {
    guard value is String(unit) &&
      @preflight.supported_unit_name(unit) &&
      !seen.contains(unit) else {
      return Err("\{label} units must be distinct literal .socket basenames.")
    }
    seen[unit] = true
    units.push(unit)
  }
  units.sort()
  match (budget.resolve)(label, root) {
    Err(message) => Err(message)
    Ok(reader) => Ok(units.map(name => load_unit(reader, name, budget)))
  }
}

///|
pub(all) enum LoadedRollout {
  Legacy(@preflight.RolloutInput)
  Staged(
    @preflight.StageInput,
    Array[@preflight.StagedCheckpoint],
    @preflight.StageInput,
    Bool,
    Map[String, Array[String]],
  )
}

///|
fn plan_environment(value : Json?) -> @preflight.Environment? {
  guard value is Some(Object(env)) &&
    env.length() == 2 &&
    env.get("ipv6") is Some(String(ipv6)) &&
    (ipv6 == "enabled" || ipv6 == "disabled" || ipv6 == "unknown") &&
    env.get("bindv6only") is Some(String(bindv6only)) &&
    (bindv6only == "0" || bindv6only == "1" || bindv6only == "unknown") else {
    return None
  }
  Some({ ipv6, bindv6only, })
}

///|
fn load_staged_plan(
  label : String,
  json : Json?,
  fallback : @preflight.Environment,
  budget : Budget,
  rebind_units : Map[String, Array[String]],
  named~ : Bool = false,
) -> Result[@preflight.StageInput, String] {
  guard json is Some(Object(fields)) else {
    return Err("\{label} must be an object.")
  }
  let mut expected_fields = if named { 3 } else { 2 }
  let environment = match fields.get("environment") {
    None => fallback
    value => {
      expected_fields += 1
      guard plan_environment(value) is Some(environment) else {
        return Err(
          "\{label} environment needs valid ipv6 and bindv6only values.",
        )
      }
      environment
    }
  }
  let rebind_all = match fields.get("rebind_all") {
    None => false
    Some(True) => {
      expected_fields += 1
      true
    }
    Some(False) => {
      expected_fields += 1
      false
    }
    _ => return Err("\{label} rebind_all must be a boolean.")
  }
  if fields.get("rebind_units") is Some(value) {
    guard label != "baseline" &&
      value is Array(values) &&
      values.length() <= @preflight.max_units else {
      return Err(
        "\{label}: rebind_units requires a list of .socket names at a checkpoint or candidate.",
      )
    }
    let units = []
    for value in values {
      guard value is String(unit) && @preflight.supported_unit_name(unit) else {
        return Err("\{label}: rebind_units requires literal .socket names.")
      }
      units.push(unit)
    }
    rebind_units[label] = units
    expected_fields += 1
  }
  match load_plan_stage(label, json, budget, expected_fields~) {
    Ok(units) => Ok({ units, environment, rebind_all, })
    Err(message) => Err(message)
  }
}

///|
fn plan_json_within_depth(value : Json, remaining : Int32) -> Bool {
  match value {
    Object(fields) =>
      remaining > 0 &&
      fields.values().all(item => plan_json_within_depth(item, remaining - 1))
    Array(items) =>
      remaining > 0 &&
      items.iter().all(item => plan_json_within_depth(item, remaining - 1))
    _ => true
  }
}

///|
pub fn decode_plan(
  text : String,
  resolve : (String, String) -> Result[Probe, String],
) -> Result[LoadedRollout, String] {
  let parsed = Some(@json.parse(text[:], reject_duplicate_keys=true)) catch {
    _ => None
  }
  guard parsed is Some(Object(fields) as document) else {
    return Err("The rollout plan must be a UTF-8 JSON object with unique keys.")
  }
  if !plan_json_within_depth(document, 12) {
    return Err(
      "The rollout plan must contain at most 12 nested objects or arrays.",
    )
  }
  let transition = fields.get("transition")
  let legacy_fields = if transition is Some(_) { 5 } else { 4 }
  let policy = fields.get("policy")
  let named_fields = if policy is Some(_) { 6 } else { 5 }
  guard fields.get("schema_version") is Some(Number(schema, ..)) &&
    plan_environment(fields.get("environment")) is Some(environment) else {
    return Err("Supply schema_version, environment, baseline and candidate.")
  }
  let checkpoints = match (schema, fields.get("checkpoints")) {
    (1.0, None) if fields.length() == legacy_fields && policy is None => None
    (2.0, Some(Array(stages))) if fields.length() == named_fields &&
      transition is None &&
      stages.length() <= @preflight.max_checkpoints => Some(stages)
    _ =>
      return Err(
        "Use schema_version 1 with optional transition, or schema_version 2 with up to \{@preflight.max_checkpoints} checkpoints.",
      )
  }
  let require_clear = match policy {
    None | Some(String("new-conflicts")) => false
    Some(String("require-clear")) => true
    _ => return Err("Policy must be new-conflicts or require-clear.")
  }
  let limit = 4 * 1024 * 1024
  let budget : Budget = { remaining: limit, resolve, }
  if checkpoints is Some(checkpoints) {
    let rebind_units : Map[String, Array[String]] = Map([])
    let baseline = match
      load_staged_plan(
        "baseline",
        fields.get("baseline"),
        environment,
        budget,
        rebind_units,
      ) {
      Ok(stage) => stage
      Err(message) => return Err(message)
    }
    let candidate = match
      load_staged_plan(
        "candidate",
        fields.get("candidate"),
        environment,
        budget,
        rebind_units,
      ) {
      Ok(stage) => stage
      Err(message) => return Err(message)
    }
    let names : Map[String, Bool] = Map([])
    let stages : Array[@preflight.StagedCheckpoint] = []
    for stage in checkpoints {
      guard stage is Object(fields) &&
        fields.get("name") is Some(String(name)) &&
        @preflight.supported_checkpoint_name(name) &&
        !names.contains(name) else {
        return Err("Use distinct literal checkpoint names.")
      }
      names[name] = true
      match
        load_staged_plan(
          name,
          Some(stage),
          environment,
          budget,
          rebind_units,
          named=true,
        ) {
        Ok(stage) => stages.push({ name, stage, })
        Err(message) => return Err(message)
      }
    }
    return Ok(Staged(baseline, stages, candidate, require_clear, rebind_units))
  }
  let baseline = match
    load_plan_stage("baseline", fields.get("baseline"), budget) {
    Ok(stage) => stage
    Err(message) => return Err(message)
  }
  budget.remaining = limit
  let candidate = match
    load_plan_stage("candidate", fields.get("candidate"), budget) {
    Ok(stage) => stage
    Err(message) => return Err(message)
  }
  budget.remaining = limit
  let transition = match transition {
    None => None
    stage =>
      match load_plan_stage("transition", stage, budget) {
        Ok(inputs) => Some(inputs)
        Err(message) => return Err(message)
      }
  }
  Ok(Legacy({ baseline, candidate, transition, environment, }))
}

///|
pub fn plan(input : LoadedRollout) -> @preflight.DeploymentPlan {
  match input {
    Staged(baseline, checkpoints, candidate, require_clear, rebind_units) =>
      { baseline, checkpoints, candidate, require_clear, rebind_units, }
    Legacy(input) => {
      let stage = fn(
        units : Array[@preflight.UnitInput],
      ) -> @preflight.StageInput {
        { units, environment: input.environment, rebind_all: false, }
      }
      let checkpoints : Array[@preflight.StagedCheckpoint] = []
      if input.transition is Some(units) {
        checkpoints.push({ name: "transition", stage: stage(units), })
      }
      {
        baseline: stage(input.baseline),
        checkpoints,
        candidate: stage(input.candidate),
        require_clear: false,
        rebind_units: Map([]),
      }
    }
  }
}
