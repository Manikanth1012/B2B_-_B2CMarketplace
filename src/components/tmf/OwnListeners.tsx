import { useCallback, useEffect, useState } from 'react'
import { SectionCard } from '../operator/shared'
import { PageLoading } from '../ui/PageLoading'
import { Callout } from '../OnboardingJourney'
import { loadListeners } from '../../lib/tmfRepo'
import type { ListenerView } from '../../lib/tmfRepo'
import { TmfListeners } from './TmfListeners'

/* The signed-in owner's own TM Forum listeners (RLS decides whose), as one
   section. Says it is not set up yet before the migration is applied. */
export function OwnListeners({ appNames, canDelete = true, title = 'Listeners' }: {
  appNames?: Map<string, string>
  canDelete?: boolean
  title?: string
}) {
  const [view, setView] = useState<ListenerView | null>(null)
  const reload = useCallback(async () => setView(await loadListeners()), [])
  useEffect(() => { void reload() }, [reload])

  return (
    <SectionCard title={title} subtitle="TM Forum hubs: where your systems are told about catalogue, quote and partnership events.">
      {!view ? <PageLoading label="Loading listeners…" /> : !view.available ? (
        <Callout tone="info" title="Not set up yet">TM Forum listeners appear here once the marketplace has switched the TM Forum APIs on.</Callout>
      ) : (
        <div className="c-stack">
          {view.loadError && <Callout tone="danger" title="Some of this did not load">{view.loadError}</Callout>}
          <TmfListeners listeners={view.listeners} outbox={view.outbox} appNames={appNames} canDelete={canDelete}
                        onChanged={() => void reload()} />
        </div>
      )}
    </SectionCard>
  )
}
