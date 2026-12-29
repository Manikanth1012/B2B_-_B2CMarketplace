// Deno only: the database connection the TMF functions share.
//
// One pooled connection per request, one transaction (decision 6). The URL
// must be the transaction pooler (port 6543): TMF_DB_URL if set, else the
// SUPABASE_DB_URL Supabase provides. `prepare: false` because the
// transaction pooler cannot hold prepared statements.
// deno-lint-ignore-file no-explicit-any
import postgres from 'npm:postgres@3.4.4'

let pool: any = null

export function db(): any {
  if (!pool) {
    const url = Deno.env.get('TMF_DB_URL') ?? Deno.env.get('SUPABASE_DB_URL')
    if (!url) throw new Error('Neither TMF_DB_URL nor SUPABASE_DB_URL is set.')
    pool = postgres(url, { prepare: false, max: 4, idle_timeout: 20, connect_timeout: 10 })
  }
  return pool
}

/** Thrown to roll a sandbox write back while still answering with its result. */
export class Rollback<T> extends Error {
  constructor(public value: T) { super('sandbox rollback') }
}

const SERVICE_CLAIMS = JSON.stringify({ role: 'service_role' })

/** As the service role: the token, binding, rate and dispatch functions. */
export function asService<T>(fn: (tx: any) => Promise<T>): Promise<T> {
  return db().begin(async (tx: any) => {
    await tx`select set_config('request.jwt.claims', ${SERVICE_CLAIMS}, true)`
    await tx.unsafe('set local role service_role')
    return fn(tx)
  })
}

/** As the database owner, for the one lookup the service role cannot make. */
export function asOwner<T>(fn: (tx: any) => Promise<T>): Promise<T> {
  return db().begin((tx: any) => fn(tx))
}

/**
 * As the application's integration user: `authenticated`, with its claims, so
 * auth.uid(), current_persona() and RLS behave as for a person signed in as
 * that user. With `rollback`, the work runs and is then undone (sandbox).
 */
export async function asUser<T>(userId: string, fn: (tx: any) => Promise<T>, opts: { rollback?: boolean } = {}): Promise<T> {
  const claims = JSON.stringify({ sub: userId, role: 'authenticated', aud: 'authenticated' })
  try {
    return await db().begin(async (tx: any) => {
      await tx.unsafe('set local role authenticated')
      await tx`select set_config('request.jwt.claims', ${claims}, true)`
      const value = await fn(tx)
      if (opts.rollback) throw new Rollback(value)
      return value
    })
  } catch (e) {
    if (e instanceof Rollback) return e.value as T
    throw e
  }
}
