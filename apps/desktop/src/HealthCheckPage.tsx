import { useEffect, useRef, useState } from "react";

import {
  downloadRedactedHealthReport,
  formatHealthCategory,
  loadLatestHealthReport,
  runHealthCheck,
  saveLatestHealthReport,
  type HealthCategoryResult,
  type HealthFinding,
  type HealthReport,
} from "./healthCheck";
import { formatBytes } from "./systemInventory";

type ScanState =
  | { status: "idle"; report: HealthReport | null }
  | { status: "scanning"; previous: HealthReport | null }
  | { status: "cancelled"; report: HealthReport | null }
  | { status: "error"; report: HealthReport | null; message: string }
  | { status: "complete"; report: HealthReport };

// Match the assistant's manual health-report import boundary. Keep the
// original collection time; exporting must not make an old scan look fresh.
const ASSISTANT_REPORT_MAX_AGE_MS = 15 * 60 * 1000;

function isAssistantReportFresh(collectedAt: number, now: number): boolean {
  return (
    Number.isSafeInteger(collectedAt) &&
    collectedAt > 0 &&
    collectedAt <= now &&
    now - collectedAt <= ASSISTANT_REPORT_MAX_AGE_MS
  );
}

function reportFromState(state: ScanState): HealthReport | null {
  if (state.status === "complete") {
    return state.report;
  }
  if (state.status === "scanning") {
    return state.previous;
  }
  return state.report;
}

function statusLabel(result: HealthCategoryResult): string {
  switch (result.status) {
    case "good":
      return "Good";
    case "attention":
      return "Attention";
    case "critical":
      return "Critical";
    case "unavailable":
      return "Unavailable";
  }
}

function evidenceWithFriendlyBytes(evidence: string): string {
  const match = evidence.match(/\((\d+) of (\d+) bytes(?: available)?\)/);
  if (!match) {
    return evidence;
  }

  const available = Number(match[1]);
  const total = Number(match[2]);

  return evidence.replace(
    match[0],
    `(${formatBytes(available)} of ${formatBytes(total)})`,
  );
}

function FindingCard({ finding }: { finding: HealthFinding }) {
  return (
    <article className={`finding-card severity-${finding.severity}`}>
      <div className="finding-heading">
        <div>
          <span className="finding-category">
            {formatHealthCategory(finding.category)}
          </span>
          <h4>{finding.title}</h4>
        </div>
        <span className={`status-badge ${finding.severity}`}>
          {finding.severity}
        </span>
      </div>
      <p>{finding.description}</p>
      <dl className="finding-details">
        <div>
          <dt>Evidence</dt>
          <dd>{evidenceWithFriendlyBytes(finding.evidence)}</dd>
        </div>
        <div>
          <dt>Recommendation</dt>
          <dd>{finding.recommendedAction}</dd>
        </div>
        <div>
          <dt>Action in P3</dt>
          <dd>Read-only — no automatic change is available.</dd>
        </div>
      </dl>
    </article>
  );
}

export function HealthCheckPage() {
  const [state, setState] = useState<ScanState>(() => {
    const report = loadLatestHealthReport();
    return report
      ? { status: "complete", report }
      : { status: "idle", report: null };
  });
  const generationRef = useRef(0);
  const [freshReport, setFreshReport] = useState<HealthReport | null>(null);
  const [exportMessage, setExportMessage] = useState("");
  const [exportNow, setExportNow] = useState(() => Date.now());
  const exportReport =
    state.status === "complete" && freshReport === state.report
      ? state.report
      : null;
  const exportAllowed =
    exportReport !== null &&
    isAssistantReportFresh(exportReport.collectedAtEpochMs, exportNow);

  useEffect(() => {
    if (!exportReport) return;
    let timer: number | undefined;
    const syncExportClock = () => {
      if (timer !== undefined) window.clearTimeout(timer);
      timer = undefined;
      const now = Date.now();
      setExportNow(now);
      const collectedAt = exportReport.collectedAtEpochMs;
      if (isAssistantReportFresh(collectedAt, now)) {
        timer = window.setTimeout(
          syncExportClock,
          ASSISTANT_REPORT_MAX_AGE_MS - (now - collectedAt) + 1,
        );
      }
    };
    syncExportClock();
    window.addEventListener("focus", syncExportClock);
    document.addEventListener("visibilitychange", syncExportClock);
    return () => {
      if (timer !== undefined) window.clearTimeout(timer);
      window.removeEventListener("focus", syncExportClock);
      document.removeEventListener("visibilitychange", syncExportClock);
    };
  }, [exportReport]);

  const startScan = () => {
    setFreshReport(null);
    setExportMessage("");
    const previous = reportFromState(state);
    const generation = generationRef.current + 1;
    generationRef.current = generation;
    setState({ status: "scanning", previous });

    runHealthCheck()
      .then((report) => {
        if (generationRef.current !== generation) {
          return;
        }
        saveLatestHealthReport(report);
        setExportNow(Date.now());
        setFreshReport(report);
        setState({ status: "complete", report });
      })
      .catch((error: unknown) => {
        if (generationRef.current !== generation) {
          return;
        }
        setState({
          status: "error",
          report: previous,
          message:
            typeof error === "object" &&
            error !== null &&
            "message" in error &&
            typeof (error as { message?: unknown }).message === "string"
              ? (error as { message: string }).message
              : error instanceof Error
                ? error.message
                : "Health Check could not complete.",
        });
      });
  };

  const cancelScan = () => {
    if (state.status !== "scanning") {
      return;
    }

    // P3 deliberately does not kill PowerShell or arbitrary OS processes.
    // Invalidating the generation safely discards a late native result and
    // prevents cancelled scans from being rendered or persisted.
    generationRef.current += 1;
    setState({ status: "cancelled", report: state.previous });
  };

  const report = reportFromState(state);

  return (
    <div className="page-stack health-page">
      <section className="health-hero">
        <div>
          <p className="eyebrow">Explainable health check</p>
          <h2>
            {state.status === "scanning"
              ? "Scanning this PC…"
              : report
                ? "Latest completed scan"
                : "Ready for the first scan"}
          </h2>
          <p className="muted">
            P3 evaluates only evidence that PC Manager can currently verify.
            Unsupported checks stay unavailable instead of being guessed.
          </p>
        </div>

        <div className="health-actions">
          {state.status === "scanning" ? (
            <button
              className="secondary-action"
              onClick={cancelScan}
              aria-label="Cancel health scan"
            >
              Cancel
            </button>
          ) : (
            <button className="primary-action" onClick={startScan}>
              {report ? "Scan again" : "Scan now"}
            </button>
          )}
          {exportReport && (
            <button
              className="secondary-action"
              disabled={!exportAllowed}
              aria-describedby="health-export-freshness"
              onClick={() => {
                const now = Date.now();
                setExportNow(now);
                if (
                  !isAssistantReportFresh(exportReport.collectedAtEpochMs, now)
                ) {
                  setExportMessage(
                    "This report cannot be imported. Scan again before exporting.",
                  );
                  return;
                }
                try {
                  downloadRedactedHealthReport(exportReport);
                  setExportMessage(
                    "Local download requested. Check the saved file before importing into your assistant.",
                  );
                } catch {
                  setExportMessage(
                    "Export unavailable. Your original report is unchanged.",
                  );
                }
              }}
            >
              Export redacted JSON
            </button>
          )}
        </div>
      </section>
      {exportReport && (
        <p id="health-export-freshness" className="muted" aria-live="polite">
          {exportAllowed
            ? "Import this report within 15 minutes of the scan."
            : "This report is no longer ready for assistant import. Scan again before exporting."}
        </p>
      )}
      {exportMessage && (
        <p className="muted" role="status">
          {exportMessage}
        </p>
      )}

      {state.status === "scanning" && (
        <section className="scan-progress" aria-live="polite">
          <span className="scan-spinner" aria-hidden="true" />
          <div>
            <strong>Collecting a fresh Windows snapshot</strong>
            <span>
              Storage and memory checks are read-only. No cleanup or
              optimization runs during Health Check.
            </span>
          </div>
        </section>
      )}

      {state.status === "cancelled" && (
        <section
          className="info-callout"
          aria-label="Scan cancelled"
          aria-live="polite"
        >
          <strong>Scan cancelled</strong>
          <span>
            A late native result will be ignored and will not replace the latest
            completed report.
          </span>
        </section>
      )}

      {state.status === "error" && (
        <section
          className="info-callout health-error"
          aria-labelledby="health-scan-error"
          aria-live="polite"
        >
          <strong id="health-scan-error">
            Health Check could not complete
          </strong>
          <span>{state.message}</span>
          <button className="secondary-action" onClick={startScan}>
            Retry
          </button>
        </section>
      )}

      {report ? (
        <>
          <section className="health-score-card">
            <div className="health-score-ring" aria-label="Health score">
              <strong>{report.score ?? "—"}</strong>
              <span>/ 100</span>
            </div>
            <div>
              <p className="eyebrow">Current score</p>
              <h3>
                {report.coveragePercent < 100
                  ? "Partial health score"
                  : "Health score"}
              </h3>
              <p className="muted">
                {report.supportedCategories} of {report.totalCategories}{" "}
                categories are supported in this version (
                {report.coveragePercent}% coverage). Unsupported categories do
                not reduce the score.
              </p>
            </div>
            <span
              className="status-badge neutral"
              role="group"
              aria-label={
                Number.isFinite(new Date(report.collectedAtEpochMs).getTime())
                  ? `Scan collected ${new Date(report.collectedAtEpochMs).toISOString()}`
                  : "Unknown scan time"
              }
            >
              {new Date(report.collectedAtEpochMs).toLocaleString()}
            </span>
          </section>

          <section aria-labelledby="health-category-results">
            <div className="section-heading">
              <div>
                <p className="eyebrow">Categories</p>
                <h3 id="health-category-results">Evidence by category</h3>
              </div>
            </div>
            <div className="health-category-grid">
              {report.categoryResults.map((result) => (
                <article
                  className={`health-category-card status-${result.status}`}
                  key={result.category}
                >
                  <div className="health-category-title">
                    <h4>{formatHealthCategory(result.category)}</h4>
                    <span>{statusLabel(result)}</span>
                  </div>
                  <strong className="category-score">
                    {result.score === null ? "—" : `${result.score}/100`}
                  </strong>
                  <p>{result.summary}</p>
                </article>
              ))}
            </div>
          </section>

          <section aria-labelledby="health-findings">
            <div className="section-heading">
              <div>
                <p className="eyebrow">Findings</p>
                <h3 id="health-findings">
                  {report.findings.length
                    ? `${report.findings.length} finding(s) need context`
                    : "No supported checks need attention"}
                </h3>
              </div>
            </div>

            {report.findings.length ? (
              <div className="finding-list">
                {report.findings.map((finding) => (
                  <FindingCard finding={finding} key={finding.id} />
                ))}
              </div>
            ) : (
              <div className="empty-health-state">
                <strong>Supported checks look comfortable.</strong>
                <span>
                  Security, Updates, and Privacy remain unavailable in P3 and
                  are not included in this score.
                </span>
              </div>
            )}
          </section>

          {report.inventoryWarnings.length > 0 && (
            <section className="inventory-warning-list">
              <p className="eyebrow">Inventory warnings</p>
              <h3>Some Windows sources were unavailable</h3>
              <ul>
                {report.inventoryWarnings.map((warning) => (
                  <li key={`${warning.source}:${warning.message}`}>
                    <strong>{warning.source}</strong>
                    <span>{warning.message}</span>
                  </li>
                ))}
              </ul>
            </section>
          )}
        </>
      ) : (
        state.status !== "scanning" && (
          <section className="empty-health-state">
            <strong>No completed Health Check yet.</strong>
            <span>
              Run a scan to evaluate real storage and memory evidence. Nothing
              is changed on the PC.
            </span>
          </section>
        )
      )}
    </div>
  );
}
