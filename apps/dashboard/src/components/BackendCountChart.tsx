"use client";

import type { RehearsalSample } from "@/lib/types";

interface BackendCountChartProps {
  samples: RehearsalSample[];
  target?: number;
}

export function BackendCountChart({
  samples,
  target = 34,
}: BackendCountChartProps) {
  const width = 680;
  const height = 220;
  const padLeft = 44;
  const padRight = 20;
  const padTop = 20;
  const padBottom = 34;

  const innerW = width - padLeft - padRight;
  const innerH = height - padTop - padBottom;

  const maxY = Math.max(target + 4, ...samples.map((s) => s.a_eligible), 36);
  const maxTicks = Math.max(
    samples.length > 0 ? Math.max(...samples.map((s) => s.ticks || s.tick)) : 10,
    samples.length,
    2,
  );

  const xFor = (tick: number) =>
    padLeft + ((Math.max(1, tick) - 1) / Math.max(1, maxTicks - 1)) * innerW;
  const yFor = (val: number) => padTop + innerH - (val / maxY) * innerH;

  const polyline = samples
    .map((s) => `${xFor(s.tick).toFixed(1)},${yFor(s.a_eligible).toFixed(1)}`)
    .join(" ");

  const yTicks = [0, Math.round(maxY / 2), target, maxY].filter(
    (v, i, arr) => arr.indexOf(v) === i,
  );

  return (
    <div className="w-full overflow-x-auto">
      <svg
        viewBox={`0 0 ${width} ${height}`}
        className="w-full min-w-[460px] h-auto"
        role="img"
        aria-label="Cluster A eligible remote echo-tls backends over rehearsal ticks"
      >
        {/* Grid lines */}
        {yTicks.map((val) => {
          const y = yFor(val);
          const isTarget = val === target;
          return (
            <g key={val}>
              <line
                x1={padLeft}
                y1={y}
                x2={width - padRight}
                y2={y}
                stroke={isTarget ? "#10b981" : "#1e293b"}
                strokeWidth={isTarget ? 1.25 : 1}
                strokeDasharray={isTarget ? "5 4" : undefined}
              />
              <text
                x={padLeft - 8}
                y={y + 4}
                textAnchor="end"
                className="fill-slate-400 text-[10px] font-mono"
              >
                {val}
              </text>
            </g>
          );
        })}

        {/* Axes */}
        <line
          x1={padLeft}
          y1={padTop}
          x2={padLeft}
          y2={height - padBottom}
          stroke="#334155"
          strokeWidth={1}
        />
        <line
          x1={padLeft}
          y1={height - padBottom}
          x2={width - padRight}
          y2={height - padBottom}
          stroke="#334155"
          strokeWidth={1}
        />

        {/* Target label */}
        <text
          x={width - padRight - 4}
          y={yFor(target) - 6}
          textAnchor="end"
          className="fill-emerald-400 text-[10px] font-mono"
        >
          target {target}/34
        </text>

        {/* X ticks */}
        {Array.from({ length: maxTicks }, (_, idx) => idx + 1).map((tick) => {
          const x = xFor(tick);
          return (
            <text
              key={tick}
              x={x}
              y={height - padBottom + 16}
              textAnchor="middle"
              className="fill-slate-400 text-[10px] font-mono"
            >
              t{tick}
            </text>
          );
        })}

        {/* Data line */}
        {samples.length > 1 ? (
          <polyline
            fill="none"
            stroke="#38bdf8"
            strokeWidth={2.5}
            points={polyline}
          />
        ) : null}

        {/* Data points */}
        {samples.map((s) => {
          const ok = s.a_eligible === target && s.global_ok && s.direct_b_ok;
          return (
            <circle
              key={s.tick}
              cx={xFor(s.tick)}
              cy={yFor(s.a_eligible)}
              r={4}
              fill={ok ? "#34d399" : "#fb7185"}
              stroke="#0f172a"
              strokeWidth={1.5}
            >
              <title>
                {`tick ${s.tick}: ${s.a_eligible}/34 backends, global=${s.global_ok}, mixed=${s.mixed_cluster}, directB=${s.direct_b_ok}`}
              </title>
            </circle>
          );
        })}

        {samples.length === 0 ? (
          <text
            x={padLeft + innerW / 2}
            y={padTop + innerH / 2}
            textAnchor="middle"
            className="fill-slate-500 text-xs font-mono"
          >
            Waiting for rehearsal sample events...
          </text>
        ) : null}
      </svg>
    </div>
  );
}
