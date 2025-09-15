#!/usr/bin/env python3
# -*- coding: utf-8 -*-

"""
Avaliação de desempenho do fpindex (Zig) em Docker.

Mede apenas:
- Memória do container (RSS)
- Tamanho em disco do índice (/var/lib/acoustid-index)
- Throughput de indexação

Gera CSVs + gráficos.

Requisitos:
  pip install numpy requests docker pandas matplotlib tqdm
"""

import os
import time
import json
import base64
from dataclasses import dataclass
from typing import List, Dict, Any

import numpy as np
import requests
import docker
import pandas as pd
import matplotlib.pyplot as plt
from tqdm import tqdm

# =========================
# CONFIGURAÇÕES DO TESTE
# =========================
BASE_URL = os.getenv("FPINDEX_BASE_URL", "http://localhost:8006")
INDEX_NAME = os.getenv("FPINDEX_INDEX", "bench")
CONTAINER_NAME = os.getenv("FPINDEX_CONTAINER", "acoustid-index-server-1")

# Tamanho do fingerprint
HASHES_PER_TRACK = 15_500
DTYPE = np.uint32

# Escala do experimento
TARGET_TRACKS = 500_000        # ajuste conforme hardware
BATCH_SIZE = 100
CHECKPOINTS = None
SEED = 42

# Pastas de saída
OUT_DIR = "./bench_results_2"
os.makedirs(OUT_DIR, exist_ok=True)

RESULTS_CSV = os.path.join(OUT_DIR, "results_timeseries.csv")
SUMMARY_CSV = os.path.join(OUT_DIR, "summary_checkpoints.csv")

# =========================
# Utilitários
# =========================

rng_global = np.random.default_rng(SEED)

def geometric_checkpoints(n_max: int) -> List[int]:
    pts = set([1_000, 2_000, 5_000])
    k = 1
    while True:
        for m in [1, 2, 5]:
            val = m * (10 ** k)
            if val <= n_max:
                pts.add(val)
        k += 1
        if 5 * (10 ** k) > n_max:
            break
    pts.add(n_max)
    return sorted(pts)

def ensure_index(index_name: str):
    url = f"{BASE_URL}/{index_name}"
    r = requests.put(url, timeout=30)
    if r.status_code not in (200, 201):
        print(f"[WARN] create index status={r.status_code} body={r.text}")
    else:
        print(f"[OK] Index {index_name} pronto.")

def api_update(index_name: str, changes: List[Dict[str, Any]]):
    url = f"{BASE_URL}/{index_name}/_update"
    payload = {"changes": changes}
    r = requests.post(url, json=payload)
    r.raise_for_status()

def api_info(index_name: str) -> Dict[str, Any]:
    url = f"{BASE_URL}/{index_name}"
    r = requests.get(url, timeout=30)
    if r.ok:
        return r.json()
    return {}

def make_track_fingerprint(track_id: int) -> np.ndarray:
    seed = (SEED * 1_000_003) ^ track_id
    rng = np.random.default_rng(seed)
    return rng.integers(0, np.iinfo(DTYPE).max, size=HASHES_PER_TRACK, dtype=DTYPE)

def to_b64_uint32(arr: np.ndarray) -> str:
    return base64.b64encode(arr.tobytes()).decode("utf-8")

# =========================
# Docker helpers
# =========================

docker_client = docker.from_env()

def get_container() -> docker.models.containers.Container:
    return docker_client.containers.get(CONTAINER_NAME)

def get_container_mem_bytes() -> int:
    c = get_container()
    stats = c.stats(stream=False)
    usage = stats.get("memory_stats", {}).get("usage", None)
    return int(usage) if usage is not None else -1

def get_index_dir_size_bytes() -> int:
    c = get_container()
    cmd = ["bash", "-lc", "du -sb /var/lib/acoustid-index | awk '{print $1}'"]
    exit_code, output = c.exec_run(cmd, stdout=True, stderr=True)
    if exit_code == 0:
        try:
            return int(output.decode("utf-8").strip().splitlines()[-1])
        except:
            return -1
    return -1

# =========================
# Métricas e logging
# =========================

@dataclass
class Measure:
    tracks_total: int
    batch_size: int
    batch_ms: int
    batch_items: int
    insert_items_per_sec: float
    mem_bytes: int
    disk_bytes: int
    info_snapshot: str

def safe_json(obj: Any) -> str:
    try:
        s = json.dumps(obj, ensure_ascii=False)
        return s if len(s) < 4096 else s[:4096] + "...(trunc)"
    except:
        return "{}"

def collect_measure(tracks_total: int, batch_ms: int, batch_items: int) -> Measure:
    mem = get_container_mem_bytes()
    disk = get_index_dir_size_bytes()
    info = api_info(INDEX_NAME)
    ips = (batch_items / (batch_ms / 1000.0)) if batch_ms > 0 else 0.0
    return Measure(
        tracks_total=tracks_total,
        batch_size=BATCH_SIZE,
        batch_ms=batch_ms,
        batch_items=batch_items,
        insert_items_per_sec=ips,
        mem_bytes=mem,
        disk_bytes=disk,
        info_snapshot=safe_json(info),
    )

def append_results_csv(measure: Measure):
    row = {
        "tracks_total": measure.tracks_total,
        "batch_size": measure.batch_size,
        "batch_ms": measure.batch_ms,
        "batch_items": measure.batch_items,
        "insert_items_per_sec": measure.insert_items_per_sec,
        "mem_bytes": measure.mem_bytes,
        "disk_bytes": measure.disk_bytes,
        "info_snapshot": measure.info_snapshot,
    }
    header = not os.path.exists(RESULTS_CSV)
    df = pd.DataFrame([row])
    df.to_csv(RESULTS_CSV, mode="a", header=header, index=False)

# =========================
# Execução do experimento
# =========================

def main():
    print("== Benchmark fpindex (somente indexação) ==")
    print(f"API: {BASE_URL} | Index: {INDEX_NAME} | Container: {CONTAINER_NAME}")
    ensure_index(INDEX_NAME)

    checkpoints = CHECKPOINTS or geometric_checkpoints(TARGET_TRACKS)
    checkpoints = [cp for cp in checkpoints if cp <= TARGET_TRACKS]
    print("Checkpoints:", checkpoints)

    current_total = 0
    next_checkpoint_idx = 0

    with tqdm(total=TARGET_TRACKS, desc="Indexando") as pbar:
        while current_total < TARGET_TRACKS:
            remaining = TARGET_TRACKS - current_total
            n_this_batch = min(BATCH_SIZE, remaining)

            changes = []
            start_id = current_total + 1
            end_id = current_total + n_this_batch
            for tid in range(start_id, end_id + 1):
                fp = make_track_fingerprint(tid)
                b64 = to_b64_uint32(fp)
                changes.append({"insert_b64": {"id": tid, "hashes_b64": b64}})

            t0 = time.perf_counter()
            api_update(INDEX_NAME, changes)
            t1 = time.perf_counter()

            batch_ms = int((t1 - t0) * 1000.0)
            current_total += n_this_batch
            pbar.update(n_this_batch)

            m = collect_measure(current_total, batch_ms, n_this_batch)
            append_results_csv(m)

            while next_checkpoint_idx < len(checkpoints) and current_total >= checkpoints[next_checkpoint_idx]:
                row = {
                    "tracks_total": current_total,
                    "mem_bytes": m.mem_bytes,
                    "disk_bytes": m.disk_bytes,
                    "insert_items_per_sec": m.insert_items_per_sec,
                }
                header = not os.path.exists(SUMMARY_CSV)
                pd.DataFrame([row]).to_csv(SUMMARY_CSV, mode="a", header=header, index=False)
                next_checkpoint_idx += 1

    print("\n== Finalizado. Gerando gráficos… ==")
    make_plots()

# def make_plots():
#     if not os.path.exists(RESULTS_CSV):
#         print("[WARN] Sem timeseries CSV; pulando gráficos.")
#         return
#     df = pd.read_csv(RESULTS_CSV)

#     plt.figure()
#     plt.plot(df["tracks_total"], df["mem_bytes"], label="Memória (bytes)")
#     plt.plot(df["tracks_total"], df["disk_bytes"], label="Disco (bytes)")
#     plt.xlabel("Tracks indexadas")
#     plt.ylabel("Bytes")
#     plt.title("Memória e Disco vs Nº de Tracks")
#     plt.legend()
#     plt.tight_layout()
#     plt.savefig(os.path.join(OUT_DIR, "mem_disk_vs_tracks.png"), dpi=150)

#     plt.figure()
#     plt.plot(df["tracks_total"], df["insert_items_per_sec"])
#     plt.xlabel("Tracks indexadas")
#     plt.ylabel("itens/s")
#     plt.title("Throughput de indexação")
#     plt.tight_layout()
#     plt.savefig(os.path.join(OUT_DIR, "throughput.png"), dpi=150)

#     df_agg = df.groupby("tracks_total", as_index=False).last()
#     df_agg["mem_per_track"] = df_agg["mem_bytes"] / df_agg["tracks_total"].clip(lower=1)
#     df_agg["disk_per_track"] = df_agg["disk_bytes"] / df_agg["tracks_total"].clip(lower=1)

#     plt.figure()
#     plt.plot(df_agg["tracks_total"], df_agg["mem_per_track"], label="Mem/track")
#     plt.plot(df_agg["tracks_total"], df_agg["disk_per_track"], label="Disco/track")
#     plt.xlabel("Tracks indexadas")
#     plt.ylabel("Bytes por track")
#     plt.title("Bytes por Track (Memória & Disco)")
#     plt.legend()
#     plt.tight_layout()
#     plt.savefig(os.path.join(OUT_DIR, "bytes_per_track.png"), dpi=150)


def make_plots():
    # Carrega timeseries
    if not os.path.exists(RESULTS_CSV):
        print("[WARN] Sem timeseries CSV; pulando gráficos.")
        return
    df = pd.read_csv(RESULTS_CSV)

    # Conversão para GB
    df["mem_gb"] = df["mem_bytes"] / (1024**3)
    df["disk_gb"] = df["disk_bytes"] / (1024**3)

    # 1) Memória e disco vs tracks
    plt.figure()
    plt.plot(df["tracks_total"], df["mem_gb"], label="Memória (GB)")
    plt.plot(df["tracks_total"], df["disk_gb"], label="Disco (GB)")
    plt.xlabel("Tracks indexadas")
    plt.ylabel("GB")
    plt.title("Memória e Disco vs Nº de Tracks")
    plt.legend()
    plt.tight_layout()
    plt.savefig(os.path.join(OUT_DIR, "mem_disk_vs_tracks.png"), dpi=150)

    # 2) Throughput de indexação (itens/s) [sem conversão]
    plt.figure()
    plt.plot(df["tracks_total"], df["insert_items_per_sec"])
    plt.xlabel("Tracks indexadas")
    plt.ylabel("itens/s")
    plt.title("Throughput de indexação")
    plt.tight_layout()
    plt.savefig(os.path.join(OUT_DIR, "throughput.png"), dpi=150)

    # 3) GB por track (mem e disco)
    df_agg = df.groupby("tracks_total", as_index=False).last()
    df_agg["mem_per_track_gb"] = df_agg["mem_bytes"] / (1024**3) / df_agg["tracks_total"].clip(lower=1)
    df_agg["disk_per_track_gb"] = df_agg["disk_bytes"] / (1024**3) / df_agg["tracks_total"].clip(lower=1)

    plt.figure()
    plt.plot(df_agg["tracks_total"], df_agg["mem_per_track_gb"], label="Mem/track (GB)")
    plt.plot(df_agg["tracks_total"], df_agg["disk_per_track_gb"], label="Disco/track (GB)")
    plt.xlabel("Tracks indexadas")
    plt.ylabel("GB por track")
    plt.title("GB por Track (Memória & Disco)")
    plt.legend()
    plt.tight_layout()
    plt.savefig(os.path.join(OUT_DIR, "gb_per_track.png"), dpi=150)


if __name__ == "__main__":
    main()
