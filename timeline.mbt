///|
/// A fully loaded plan. Omitted legacy transitions are represented by no
/// checkpoints. A declaration is scoped to its own stage.
pub(all) struct DeploymentPlan {
  baseline : StageInput
  checkpoints : Array[StagedCheckpoint]
  candidate : StageInput
  require_clear : Bool
  rebind_units : Map[String, Array[String]]
}

///|
#derive(@json.ToJson)
pub(all) struct PendingRebind {
  unit : String
  since : String
}

///|
pub extend PendingRebind with @json.ToJson::{to_json}

///|
#derive(@json.ToJson)
pub(all) struct RebindStep {
  stage : String
  changes : Array[RebindChange]
  declared : Array[String]
  rebind_all : Bool
  pending : Array[PendingRebind]
}

///|
pub extend RebindStep with @json.ToJson::{to_json}

///|
fn DeploymentPlan::ordered(self : DeploymentPlan) -> Array[StagedCheckpoint] {
  let stages = self.checkpoints.copy()
  stages.push({ name: "candidate", stage: self.candidate, })
  stages
}

///|
fn DeploymentPlan::evaluate(self : DeploymentPlan) -> CheckpointRolloutReport {
  analyze_staged_rollout_with_rebinds(
    self.baseline,
    self.checkpoints,
    self.candidate,
    self.rebind_units,
    require_clear=self.require_clear,
  )
}

///|
/// Explain every retained binding change, including unconfirmed changes
/// inherited from an earlier stage. Removing a unit ends its pending interval.
/// A trace describes declarations. It does not certify a live deployment.
pub fn trace_rebinds(
  plan : DeploymentPlan,
) -> Result[Array[RebindStep], String] {
  let validation = plan.evaluate()
  if validation.exit_code == 3 {
    return Err("Invalid rollout input or rebind declaration.")
  }
  let mut previous = plan.baseline
  let mut waiting : Map[String, String] = Map([])
  let steps : Array[RebindStep] = []
  for item in plan.ordered() {
    let current = item.stage
    let changes = match preview_rebinds(previous, current) {
      Ok(changes) => changes
      Err(message) => return Err("\{item.name}: \{message}")
    }
    let declared = plan.rebind_units.get(item.name).unwrap_or([]).copy()
    declared.sort_by(compare_ascii_paths)
    let next : Map[String, String] = Map([])
    if !current.rebind_all {
      for unit in current.units {
        if !declared.contains(unit.name) {
          if waiting.get(unit.name) is Some(since) {
            next[unit.name] = since
          } else if changes.any(change => change.unit == unit.name) {
            next[unit.name] = item.name
          }
        }
      }
    }
    let names = next.keys().collect()
    names.sort_by(compare_ascii_paths)
    let pending = names.map(unit => PendingRebind::{ unit, since: next[unit], })
    steps.push({
      stage: item.name,
      changes,
      declared,
      rebind_all: current.rebind_all,
      pending,
    })
    waiting = next
    previous = current
  }
  Ok(steps)
}
