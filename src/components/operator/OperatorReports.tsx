import { useEffect, useState } from 'react'
import { ChevronRight } from 'lucide-react'
import { PageHeader, SectionCard } from './shared'
import { ReportPage } from '../reports/ReportPage'
import { SECTION_LABEL, reportsForPersona } from '../../lib/reports'
import type { ReportDef, ReportOptions } from '../../lib/reports'
import { loadReportOptions } from '../../lib/reportsRepo'

/* Operator › Reports (spec 28 §2): the reports the operator may run, grouped
   by section, and the one being read. The filter choices (markets, sellers,
   accounts…) are loaded once for all of them. */
export function OperatorReports({ focus }: { focus?: string | null }) {
  const reports = reportsForPersona('operator')
  const [openId, setOpenId] = useState<string | null>(() => (focus && reports.some(r => r.id === focus) ? focus : null))
  const [options, setOptions] = useState<ReportOptions | undefined>(undefined)

  useEffect(() => {
    let live = true
    loadReportOptions().then(o => { if (live) setOptions(o) })
    return () => { live = false }
  }, [])

  const open = reports.find(r => r.id === openId)
  if (open) return <ReportPage key={open.id} def={open} options={options} onBack={() => setOpenId(null)} />

  const sections = [...new Set(reports.map(r => r.section))]
  return (
    <div className="op-report">
      <PageHeader title="Reports"
        description="Finance reports with filters, totals per currency, a chart and a CSV export. Pick one to run it." />
      {sections.map(s => (
        <SectionCard key={s} title={SECTION_LABEL[s]} level={2}>
          <ul className="op-report__list">
            {reports.filter(r => r.section === s).map((r: ReportDef) => (
              <li key={r.id}>
                <button type="button" className="op-report__item" onClick={() => setOpenId(r.id)}>
                  <span className="op-report__item-text">
                    <span className="op-report__item-title">{r.title}</span>
                    <span className="op-report__item-desc">{r.answers}</span>
                  </span>
                  <ChevronRight size={16} aria-hidden="true" />
                </button>
              </li>
            ))}
          </ul>
        </SectionCard>
      ))}
    </div>
  )
}
