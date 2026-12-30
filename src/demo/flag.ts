/* Whether this build offers the demo logins (spec 38 part 9, SEC-12).
 *
 * Off unless the build sets `VITE_DEMO_LOGINS=true`. Vite replaces the
 * expression at build time, so in a production build this is the constant
 * `false` and everything behind it is dropped from the bundle. */
export const DEMO_LOGINS: boolean = import.meta.env.VITE_DEMO_LOGINS === 'true'
