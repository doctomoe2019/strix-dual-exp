#!/usr/bin/env python3
"""Sample a host once a second while a candidate runs.

One CSV line per sample: the SoC, GPU and NVMe temperatures, the NVMe's reads
and average read latency over the interval, free memory, the GPU's used
memory, CPU busy and the pressure-stall averages. It explains after the fact
whether a slow phase was the drive, the heat or the memory.

Usage: ds41-sampler.py OUT.csv [INTERVAL_S]      (stop it with SIGTERM)
"""
import os
import sys
import time

HEADER = ("time,k10temp_c,amdgpu_c,nvme_c,mem_avail_mib,gtt_mib,cpu_busy_pct,"
          "psi_cpu_some,psi_mem_some,psi_io_some,nvme_reads,nvme_kib,"
          "nvme_us_per_read,nvme_busy_pct")


def read(path):
    try:
        with open(path) as file:
            return file.read()
    except OSError:
        return ""


def hwmon_temp(name):
    """Degrees C of the hwmon device called `name`, or "" when there is none."""
    for entry in os.listdir("/sys/class/hwmon"):
        if read(f"/sys/class/hwmon/{entry}/name").strip() == name:
            value = read(f"/sys/class/hwmon/{entry}/temp1_input").strip()
            return round(int(value) / 1000, 1) if value.isdigit() else ""
    return ""


def meminfo_mib(field):
    for line in read("/proc/meminfo").splitlines():
        if line.startswith(field + ":"):
            return int(line.split()[1]) // 1024
    return ""


def gtt_mib():
    value = read("/sys/class/drm/card0/device/mem_info_gtt_used").strip()
    return int(value) // (1 << 20) if value.isdigit() else ""


def cpu_total_and_idle():
    values = [int(v) for v in read("/proc/stat").splitlines()[0].split()[1:]]
    return sum(values), values[3] + values[4]


def psi_some(kind):
    for line in read(f"/proc/pressure/{kind}").splitlines():
        if line.startswith("some"):
            return line.split("avg10=")[1].split()[0]
    return ""


def nvme():
    """(read I/Os, read sectors, read ticks ms, io ticks ms) of the system NVMe."""
    fields = read("/sys/block/nvme0n1/stat").split()
    return int(fields[0]), int(fields[2]), int(fields[3]), int(fields[9])


def main() -> int:
    path = sys.argv[1]
    interval = float(sys.argv[2]) if len(sys.argv) > 2 else 1.0
    disk_last, cpu_last, t_last = nvme(), cpu_total_and_idle(), time.time()
    with open(path, "a", buffering=1) as out:
        out.write(HEADER + "\n")
        while True:
            time.sleep(interval)
            disk, cpu, now = nvme(), cpu_total_and_idle(), time.time()
            seconds, reads = now - t_last, disk[0] - disk_last[0]
            cpu_total = cpu[0] - cpu_last[0]
            out.write(",".join(str(value) for value in (
                time.strftime("%H:%M:%S"),
                hwmon_temp("k10temp"), hwmon_temp("amdgpu"), hwmon_temp("nvme"),
                meminfo_mib("MemAvailable"), gtt_mib(),
                round(100 * (1 - (cpu[1] - cpu_last[1]) / cpu_total), 1) if cpu_total else "",
                psi_some("cpu"), psi_some("memory"), psi_some("io"),
                reads,
                round((disk[1] - disk_last[1]) * 512 / 1024),
                round(1000 * (disk[2] - disk_last[2]) / reads) if reads else "",
                round(100 * (disk[3] - disk_last[3]) / (seconds * 1000), 1),
            )) + "\n")
            disk_last, cpu_last, t_last = disk, cpu, now


if __name__ == "__main__":
    raise SystemExit(main())
