import type { Context, Published, Scope } from "./types"

// Route owners and nested focus/selection owners can mount independently.
// Removing a publisher restores the previous value of each field.
export class ActionContext {
  private publishers = new Map<symbol, Published>()
  private listeners = new Set<() => void>()
  private active = true
  private scope: Scope

  constructor(scope: Scope) {
    this.scope = structuredClone(scope)
  }

  mount() {
    this.active = true
    return () => {
      this.active = false
      this.changed()
    }
  }

  update(scope: Scope) {
    if (JSON.stringify(scope) === JSON.stringify(this.scope)) return
    this.scope = structuredClone(scope)
    this.publishers.clear()
    this.changed()
  }

  publish(fields: Published) {
    const key = Symbol()
    this.publishers.set(key, structuredClone(fields))
    this.changed()
    return () => {
      if (this.publishers.delete(key)) this.changed()
    }
  }

  snapshot(owner?: string): Context {
    const fields: Published = Object.assign({}, ...this.publishers.values())
    // A provider can bind the same record to additional state, such as Job dependencies.
    if (fields.current?.revisions) {
      const { revisions, ...target } = fields.current
      fields.current = { ...target, revision: (owner && revisions[owner]) ?? target.revision }
    }
    return structuredClone({ ...fields, ...this.scope, account: this.active ? this.scope.account : 0, selection: fields.selection ?? [] })
  }

  subscribe(listener: () => void) {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }

  private changed() {
    this.listeners.forEach((listener) => listener())
  }
}
