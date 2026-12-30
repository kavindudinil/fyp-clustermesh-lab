#!/usr/bin/env python3
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

import numpy as np
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import (
    accuracy_score,
    confusion_matrix,
    f1_score,
    log_loss,
    precision_score,
    recall_score,
    roc_auc_score,
)

ALPHA = 0.35
THRESHOLD = 0.5
REG_C = 1.0

FEATURE_ORDER = [
    "native_is_connect_refused",
    "native_latency_ms",
    "remaining_budget_ratio",
    "snapshot_age_s",
    "native_fail_streak",
    "fb_recent_fail_rate",
    "fb_consec_fail_streak",
]


def clamp(v: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, v))


def sigmoid(z: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-np.clip(z, -500.0, 500.0)))


def load_episodes(base_dir: Path):
    rows_x, rows_y, rows_ep, ep_meta = [], [], [], []
    for ep_dir in sorted(base_dir.glob("train-*")):
        jsonl_path = ep_dir / "cached-retry.jsonl"
        meta_path = ep_dir / "episode-meta.json"
        if not jsonl_path.is_file() or not meta_path.is_file():
            continue

        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        records = [
            json.loads(line)
            for line in jsonl_path.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        records.sort(key=lambda r: int(r.get("seq", 0)))

        consec_native_fails = 0
        fb_ewma = 0.0
        consec_fb_fails = 0
        ep_y1 = 0
        ep_y0 = 0

        for rec in records:
            attempts = rec.get("attempts") or []
            if not attempts:
                continue
            a0 = attempts[0]
            if a0.get("ok") is True:
                consec_native_fails = 0
                consec_fb_fails = 0
                continue

            consec_native_fails += 1
            if rec.get("fallback_used") is not True:
                continue

            deadline_ms = float(rec.get("deadline_ms") or 1000.0)
            if deadline_ms <= 0:
                deadline_ms = 1000.0
            a0_lat = float(a0.get("latency_ms") or 0.0)
            rem_ratio = clamp((deadline_ms - a0_lat) / deadline_ms, 0.0, 1.0)
            snap_age_s = float(rec.get("snapshot_age_ms") or 0.0) / 1000.0
            is_refused = 1.0 if a0.get("error_class") == "connect_refused" else 0.0

            # Extract features strictly from prior state + Attempt 1 (zero leakage)
            rows_x.append([
                is_refused,
                a0_lat,
                rem_ratio,
                snap_age_s,
                float(min(consec_native_fails, 50)),
                float(fb_ewma),
                float(min(consec_fb_fails, 10)),
            ])
            y_val = 1 if (rec.get("success") is True and rec.get("path_used") == "fallback") else 0
            rows_y.append(y_val)
            rows_ep.append(ep_dir.name)
            if y_val == 1:
                ep_y1 += 1
            else:
                ep_y0 += 1

            # Update fallback history AFTER feature extraction
            fail_obs = 0.0 if y_val == 1 else 1.0
            fb_ewma = ALPHA * fail_obs + (1.0 - ALPHA) * fb_ewma
            consec_fb_fails = 0 if y_val == 1 else (consec_fb_fails + 1)

        ep_meta.append({
            "episode_id": ep_dir.name,
            "mode": meta.get("mode", "unknown"),
            "n_fb": ep_y1 + ep_y0,
            "y1": ep_y1,
            "y0": ep_y0,
            "start_utc": meta.get("start_utc"),
            "revoked_utc": meta.get("revoked_utc"),
            "end_utc": meta.get("end_utc"),
        })

    return np.array(rows_x, dtype=np.float64), np.array(rows_y, dtype=np.int64), np.array(rows_ep), ep_meta


def fit_logreg(X: np.ndarray, y: np.ndarray, c_val: float = REG_C):
    mean = X.mean(axis=0)
    scale = X.std(axis=0)
    zero_var = scale < 1e-12
    safe_scale = np.where(zero_var, 1.0, scale)

    X_std = (X - mean) / safe_scale
    X_std[:, zero_var] = 0.0

    clf = LogisticRegression(C=c_val, max_iter=1000, solver="lbfgs")
    clf.fit(X_std, y)

    w_std = clf.coef_[0].copy()
    w_std[zero_var] = 0.0
    b_std = float(clf.intercept_[0])

    w_raw = np.where(zero_var, 0.0, w_std / safe_scale)
    b_raw = float(b_std - np.sum(np.where(zero_var, 0.0, w_std * mean / safe_scale)))
    return clf, mean, scale, zero_var, w_std, b_std, w_raw, b_raw


def run_loeo(X: np.ndarray, y: np.ndarray, eps: np.ndarray, label: str):
    unique_eps = sorted(set(eps.tolist()))
    oof_prob = np.zeros(len(y), dtype=np.float64)
    per_ep = []

    for held in unique_eps:
        val_mask = eps == held
        trn_mask = ~val_mask
        _, _, _, _, _, _, w_raw, b_raw = fit_logreg(X[trn_mask], y[trn_mask])
        probs = sigmoid(X[val_mask] @ w_raw + b_raw)
        oof_prob[val_mask] = probs
        preds = (probs >= THRESHOLD).astype(np.int64)
        yv = y[val_mask]
        fp = int(np.sum((preds == 1) & (yv == 0)))
        fn = int(np.sum((preds == 0) & (yv == 1)))
        per_ep.append({
            "episode_id": held,
            "n": int(len(yv)),
            "accuracy": round(float(accuracy_score(yv, preds)), 6),
            "fp": fp,
            "fn": fn,
        })

    oof_pred = (oof_prob >= THRESHOLD).astype(np.int64)
    tn, fp, fn, tp = confusion_matrix(y, oof_pred, labels=[0, 1]).ravel()
    metrics = {
        "accuracy": round(float(accuracy_score(y, oof_pred)), 6),
        "precision": round(float(precision_score(y, oof_pred, zero_division=0)), 6),
        "recall": round(float(recall_score(y, oof_pred, zero_division=0)), 6),
        "f1": round(float(f1_score(y, oof_pred, zero_division=0)), 6),
        "log_loss": round(float(log_loss(y, np.clip(oof_prob, 1e-12, 1.0 - 1e-12))), 6),
        "roc_auc": round(float(roc_auc_score(y, oof_prob)), 6),
        "confusion_matrix": {"tn": int(tn), "fp": int(fp), "fn": int(fn), "tp": int(tp)},
        "per_episode": per_ep,
    }
    print(f"\n=== LOEO-CV: {label} ===")
    print(
        f"acc={metrics['accuracy']:.4f} prec={metrics['precision']:.4f} "
        f"rec={metrics['recall']:.4f} f1={metrics['f1']:.4f} "
        f"logloss={metrics['log_loss']:.4f} auc={metrics['roc_auc']:.4f} "
        f"(tn={tn} fp={fp} fn={fn} tp={tp})"
    )
    for row in per_ep:
        print(f"  {row['episode_id']:<16} n={row['n']:<4} acc={row['accuracy']:.4f} fp={row['fp']} fn={row['fn']}")
    return metrics


def main():
    base_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.home() / "step14-train-evidence"
    out_path = Path(sys.argv[2]) if len(sys.argv) > 2 else base_dir / "model-weights.json"

    X, y, eps, ep_meta = load_episodes(base_dir)
    if len(y) == 0:
        raise SystemExit("ERROR: no fallback rows found")

    print(f"Loaded {len(y)} rows across {len(ep_meta)} episodes (y1={int(y.sum())}, y0={int((y==0).sum())})")
    print("\n=== FEATURE DIAGNOSTICS ===")
    print(f"{'feature':<27} {'mean':>9} {'std':>9} {'y1_mean':>9} {'y0_mean':>9}")
    for i, name in enumerate(FEATURE_ORDER):
        col = X[:, i]
        flag = "  [CONSTANT]" if col.std() < 1e-12 else ""
        print(f"{name:<27} {col.mean():9.3f} {col.std():9.3f} {col[y==1].mean():9.3f} {col[y==0].mean():9.3f}{flag}")

    loeo_7 = run_loeo(X, y, eps, "7 features (full locked spec)")
    keep_idx = [i for i, n in enumerate(FEATURE_ORDER) if n != "snapshot_age_s"]
    loeo_6 = run_loeo(X[:, keep_idx], y, eps, "6 features (ablation without snapshot_age_s)")

    clf, mean, scale, zero_var, w_std, b_std, w_raw, b_raw = fit_logreg(X, y)
    safe_scale = np.where(zero_var, 1.0, scale)
    X_std = (X - mean) / safe_scale
    X_std[:, zero_var] = 0.0
    sklearn_prob = clf.predict_proba(X_std)[:, 1]
    raw_prob = sigmoid(X @ w_raw + b_raw)
    max_diff = float(np.max(np.abs(sklearn_prob - raw_prob)))

    print(f"\n=== FULL FIT WEIGHTS (max |sklearn - raw_sigmoid| = {max_diff:.2e}) ===")
    for i, name in enumerate(FEATURE_ORDER):
        print(f"  {name:<27} w_std={w_std[i]:+8.4f}  w_raw={w_raw[i]:+10.6f}")
    print(f"  {'bias':<27} b_std={b_std:+8.4f}  b_raw={b_raw:+10.6f}")

    artifact = {
        "schema_version": "step14-logreg-v1",
        "model_type": "logistic_regression",
        "created_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "regularization_C": REG_C,
        "alpha_ewma": ALPHA,
        "threshold": THRESHOLD,
        "feature_order": FEATURE_ORDER,
        "raw_weights": [float(v) for v in w_raw],
        "raw_bias": float(b_raw),
        "standardized_weights": [float(v) for v in w_std],
        "standardized_bias": float(b_std),
        "scaler_mean": [float(v) for v in mean],
        "scaler_scale": [float(v) for v in scale],
        "zero_variance_features": [FEATURE_ORDER[i] for i in range(len(FEATURE_ORDER)) if zero_var[i]],
        "n_samples": int(len(y)),
        "class_counts": {"y1": int(y.sum()), "y0": int((y == 0).sum())},
        "training_episodes": ep_meta,
        "loeo_cv_metrics": loeo_7,
        "loeo_cv_ablation_no_snapshot_age": loeo_6,
        "full_fit_verification_max_diff": max_diff,
    }
    out_path.write_text(json.dumps(artifact, indent=2) + "\n", encoding="utf-8")
    print(f"\n[OK] Wrote {out_path}")


if __name__ == "__main__":
    main()
