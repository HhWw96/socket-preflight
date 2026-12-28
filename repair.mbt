///|
/// Differences at a single aligned checkpoint. Counts include repeated
/// bindings. Truncated scans cannot establish the absence of a conflict.
#derive(@json.ToJson)
pub(all) struct RepairStage {
  stage : String
  resolved : Array[Conflict]
  introduced : Array[Conflict]
  retained : Array[Conflict]
  uncertain : Array[Conflict]
}

///|
pub extend RepairStage with @json.ToJson::{to_json}

///|
#derive(@json.ToJson)
pub(all) struct RepairReport {
  version : String
  mode : String
  status : String
  exit_code : Int32
  complete : Bool
  differences : Array[String]
  stages : Array[RepairStage]
  timeline : Array[RebindStep]
  original_exit : Int32
  proposed_exit : Int32
}

///|
pub extend RepairReport with @json.ToJson::{to_json}

///|
fn endpoint_keys(report : Report, temporary : String) -> Array[String] {
  let keys : Array[String] = []
  for unit in report.units {
    keys.push(unit.name)
    for listener in unit.comparable_listeners {
      let mode = listener.ipv6_mode.unwrap_or("")
      let port = if unit.name == temporary { 0 } else { listener.port }
      keys.push(
        "\{unit.name}|\{listener.family}|\{listener.address}|\{mode}|\{port}",
      )
    }
  }
  keys.sort_by(compare_ascii_paths)
  keys
}

///|
fn at_stage(plan : DeploymentPlan, name : String) -> StageInput? {
  if name == "baseline" {
    return Some(plan.baseline)
  }
  if name == "candidate" {
    return Some(plan.candidate)
  }
  for point in plan.checkpoints {
    if point.name == name {
      return Some(point.stage)
    }
  }
  None
}

///|
fn repair_delta(name : String, left : Report, right : Report) -> RepairStage {
  let diff = compare_groups(left, right, true)
  {
    stage: name,
    resolved: diff.resolved_conflicts,
    introduced: diff.new_conflicts,
    retained: diff.existing_conflicts,
    uncertain: diff.uncertain_new + diff.uncertain_resolved,
  }
}

///|
/// Compare an original and a proposed rollout. Only temporary TCP ports of
/// the selected unit may differ. A successful result is not a gate receipt.
pub fn compare_repairs(
  original : DeploymentPlan,
  proposed : DeploymentPlan,
  temporary_unit : String,
) -> RepairReport {
  let before = original.evaluate()
  let after = proposed.evaluate()
  let reasons : Array[String] = []
  let deltas : Array[RepairStage] = []
  let mut timeline : Array[RebindStep] = []
  let mut covered = before.complete && after.complete
  let invalid = before.exit_code == 3 ||
    after.exit_code == 3 ||
    !supported_unit_name(temporary_unit)
  if invalid {
    reasons.push("invalid plan, unit, or declaration")
  } else {
    if original.require_clear != proposed.require_clear {
      reasons.push("policy changed")
    }
    if original.checkpoints.map(p => p.name) !=
      proposed.checkpoints.map(p => p.name) {
      reasons.push("checkpoint sequence changed")
    }
    match trace_rebinds(proposed) {
      Ok(steps) => {
        timeline = steps
        for step in steps {
          for waiting in step.pending {
            reasons.push(
              "\{step.stage}: \{waiting.unit} unconfirmed since \{waiting.since}",
            )
          }
        }
      }
      Err(error) => {
        reasons.push(error)
        covered = false
      }
    }
    if !before.complete {
      reasons.push("original coverage incomplete")
    }
    if !after.complete {
      reasons.push("proposed coverage incomplete")
    }
    let steps = [
        StagedCheckpoint::{ name: "baseline", stage: original.baseline, },
      ] +
      original.ordered()
    for point in steps {
      let name = point.name
      let a = point.stage
      guard at_stage(proposed, name) is Some(b) else { continue }
      let left = analyze_group(a.units, a.environment)
      let right = analyze_group(b.units, b.environment)
      let boundary = name == "baseline" || name == "candidate"
      let unit = if boundary { "" } else { temporary_unit }
      if target_changed(a.environment, b.environment) {
        reasons.push("\{name}: environment changed")
      }
      if endpoint_keys(left, unit) != endpoint_keys(right, unit) {
        reasons.push(
          "\{name}: units or effective bindings changed outside allowed ports",
        )
      }
      if name != "baseline" {
        deltas.push(repair_delta(name, left, right))
      }
    }
  }
  let resolved = deltas.any(d => {
    d.resolved.any(c => {
      c.first.unit == temporary_unit || c.second.unit == temporary_unit
    })
  })
  let regression = deltas.any(d => !d.introduced.is_empty())
  let (status, code) = if invalid {
    ("input_error", 3)
  } else if !covered || !reasons.is_empty() {
    ("unverified", 2)
  } else if after.exit_code == 1 || regression {
    ("conflict", 1)
  } else if !resolved || before.exit_code != 1 {
    ("no_matching_conflict", 2)
  } else {
    ("verified", 0)
  }
  {
    version,
    mode: "strict",
    status,
    exit_code: code,
    complete: covered && !invalid,
    differences: reasons,
    stages: deltas,
    timeline,
    original_exit: before.exit_code,
    proposed_exit: after.exit_code,
  }
}
