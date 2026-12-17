import SyrusModel.PluginClosure

/-!
# Plugin host: every contribution channel uses the same callable gate

Requirement: "A contribution is callable only when its owner and complete
required dependency closure are installed, compatible, enabled, and healthy."

A plugin contributes through two channels. Providers go through
`PluginRegistry.providers_for`, which keeps plugins that are enabled and
`registrations_healthy?` (`PluginClosure.registrations_iff`). `while_enabled`
effects (chat session rehydrators, credential probes, Coworkers' chat and
schedule extensions) go through `Syrus::Installer`, whose
`enabled_plugin_names` filters by `PluginRegistry.health`'s `healthy?`. A
failed plugin is unhealthy, so the effect registrations that survive a boot
block's registry restore (`Definition#install!`) never install either.

Proved over every acyclic dependency graph on up to three plugins and every
enabled, broken and non-conforming set (`native_decide`,
`channels_agree_and_effects_iff_closure`): effects install exactly for
"enabled, and the whole required closure enabled, sound and conforming";
providers are handed out exactly for "enabled, sound, and every dependency's
required closure enabled, sound and conforming"; effects never outrun
providers (`effects_within_providers`); and the channels differ only for a
plugin itself left `:non_conforming`, whose providers are handed out while its
effects stay uninstalled (`providers_outran_effects`).

Bug history: the Installer used to install every merely enabled plugin, so a
degraded, failed or broken-dependency plugin kept its effects while its
providers were withheld (`effectBefore`, `effects_outran_providers`); and a
non-conforming plugin over a broken dependency kept handing out providers
until propagation also re-marked non-conforming plugins
(`providerCallableBefore`, `nonconforming_providers_over_broken`).
-/

namespace SyrusModel
namespace EffectHealth

open PluginClosure

/-- Local soundness of an enabled plugin: not broken itself, and every hard
    dependency enabled (a disabled dependency degrades, `status_for`). -/
def localSound (n : Nat) (deps : Graph) (enabled broken : List Bool) : List Bool :=
  (List.range n).map (fun p =>
    !broken.getD p false && (deps p).all (fun d => enabled.getD d false))

/-- `status_for` with conformance: `non_conforming` replaces only `ok`. -/
def localState (n : Nat) (deps : Graph) (enabled broken nonConf : List Bool) : List Local :=
  (List.range n).map (fun p =>
    if !(localSound n deps enabled broken).getD p false then .broken
    else if nonConf.getD p false then .nonConf else .ok)

def healthy (n : Nat) (deps : Graph) (enabled broken : List Bool)
    (nonConf : List Bool) : List Bool :=
  propagate n deps (soundOf (localState n deps enabled broken nonConf))

/-- `providers_for`: enabled and `registrations_healthy?`. -/
def providerCallable (n : Nat) (deps : Graph) (enabled broken : List Bool)
    (nonConf : List Bool) (p : Nat) : Bool :=
  enabled.getD p false && registrations n deps (localState n deps enabled broken nonConf) p

/-- `providers_for` before propagation re-marked non-conforming plugins. -/
def providerCallableBefore (n : Nat) (deps : Graph) (enabled broken : List Bool)
    (nonConf : List Bool) (p : Nat) : Bool :=
  enabled.getD p false && registrationsBefore n deps (localState n deps enabled broken nonConf) p

/-- Installer before the fix: enabled only. -/
def effectBefore (enabled : List Bool) (p : Nat) : Bool := enabled.getD p false

/-- Installer after the fix: enabled and `healthy?`. -/
def effectAfter (n : Nat) (deps : Graph) (enabled broken : List Bool)
    (nonConf : List Bool) (p : Nat) : Bool :=
  enabled.getD p false && (healthy n deps enabled broken nonConf).getD p false

/-- Enabled, not broken, and every required dependency likewise, transitively. -/
def closureOk (deps : Graph) (enabled broken : List Bool) : Nat → Nat → Bool
  | 0, p => enabled.getD p false && !broken.getD p false
  | fuel + 1, p => enabled.getD p false && !broken.getD p false && (deps p).all (closureOk deps enabled broken fuel)

/-- Was: effects == providers == closure, over enabled and broken sets. Now
    also over non-conforming sets: effects == closure (with a non-conforming
    plugin counted as broken), providers == the same closure except the
    plugin's own conformance, effects imply providers, and providers imply
    effects unless the plugin itself is left non-conforming. -/
def check (n : Nat) : Bool :=
  (allMasks n n).all (fun ms => (allBools n).all (fun enabled => (allBools n).all (fun broken =>
    (allBools n).all (fun nonConf =>
    let g := graphOf n ms
    let unsound := (List.range n).map (fun p => broken.getD p false || nonConf.getD p false)
    (List.range n).all (fun p =>
      let left := (localState n g enabled broken nonConf).getD p .broken == .nonConf
      effectAfter n g enabled broken nonConf p == closureOk g enabled unsound n p &&
      providerCallable n g enabled broken nonConf p ==
        (enabled.getD p false && !broken.getD p false &&
          (g p).all (closureOk g enabled unsound n)) &&
      (!effectAfter n g enabled broken nonConf p || providerCallable n g enabled broken nonConf p) &&
      (left || effectAfter n g enabled broken nonConf p == providerCallable n g enabled broken nonConf p))))))

theorem channels_agree_and_effects_iff_closure : (List.range 4).all check = true := by native_decide

/-- Effects never outrun providers: shown inside `check` above; restated for
    the case without non-conforming plugins, where the channels agree. -/
theorem effects_within_providers :
    (List.range 4).all (fun n => (allMasks n n).all (fun ms => (allBools n).all (fun enabled =>
      (allBools n).all (fun broken => (List.range n).all (fun p =>
        effectAfter n (graphOf n ms) enabled broken [] p ==
          providerCallable n (graphOf n ms) enabled broken [] p))))) = true := by native_decide

/-- Finding: an enabled, otherwise sound, non-conforming plugin hands out
    its providers while its `while_enabled` effects stay uninstalled. -/
theorem providers_outran_effects :
    providerCallable 1 (fun _ => []) [true] [false] [true] 0 = true ∧
      effectAfter 1 (fun _ => []) [true] [false] [true] 0 = false := by
  decide

/-- Finding (before): plugin 1 is enabled and non-conforming over plugin 0,
    which is enabled but failed. Plugin 1's providers were handed out while
    plugin 0's were withheld; now they are withheld too. -/
theorem nonconforming_providers_over_broken :
    let deps : Graph := fun p => if p = 1 then [0] else []
    providerCallableBefore 2 deps [true, true] [true, false] [false, true] 1 = true ∧
      providerCallable 2 deps [true, true] [true, false] [false, true] 1 = false := by
  decide

/-- The gap: plugin 1 depends on plugin 0, which is disabled. Plugin 1's
    providers were withheld while its effects still installed. -/
theorem effects_outran_providers :
    let deps : Graph := fun p => if p = 1 then [0] else []
    effectBefore [false, true] 1 = true ∧ providerCallable 2 deps [false, true] [false, false] [] 1 = false := by
  decide

/-- A plugin that failed to load stays enabled by the operator's flag but is
    broken; before, its effects installed. -/
theorem failed_load_effects :
    effectBefore [true] 0 = true ∧ effectAfter 1 (fun _ => []) [true] [true] [] 0 = false := by
  decide

end EffectHealth
end SyrusModel
