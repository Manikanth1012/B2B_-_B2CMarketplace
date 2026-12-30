import { DEMO_LOGINS } from './flag'

/* The one door into `src/demo/` (spec 38 part 9, SEC-12).
 *
 * The demo's accounts, passwords and persona cards are a dynamic import behind
 * the build flag. Without `VITE_DEMO_LOGINS=true` the branch is dead at build
 * time and the chunk is never emitted, so a production bundle contains none of
 * them. This file holds no credentials itself. */
export type DemoModule = typeof import('./index')

let loaded: DemoModule | null = null

/** Loads the demo module once, or resolves to null in a build without it. */
export async function loadDemo(): Promise<DemoModule | null> {
  if (!DEMO_LOGINS) return null
  if (!loaded) loaded = await import('./index')
  return loaded
}

/** The demo module if it has been loaded, else null. `main.tsx` loads it
    before the first render when the flag is on, so screens can read it
    synchronously. */
export const demoModule = (): DemoModule | null => (DEMO_LOGINS ? loaded : null)

/** The shared demo accounts, or null in a build without the demo. */
export function demoAccountEmails(): ReadonlySet<string> | null {
  if (!DEMO_LOGINS || !loaded) return null
  return loaded.DEMO_ACCOUNT_EMAILS
}
