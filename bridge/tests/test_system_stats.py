"""Unit tests for GET /system/stats host metric collectors."""
import unittest

from test_bridge import rc


class SystemStatsParsersTest(unittest.TestCase):
    def test_parse_proc_stat_cpu_and_percent(self):
        sample1 = rc._parse_proc_stat_cpu(
            "cpu  1000 100 200 5000 300 0 50 0 0 0\n"
            "cpu0 500 50 100 2500 150 0 25 0 0 0\n"
        )
        sample2 = rc._parse_proc_stat_cpu(
            "cpu  1200 100 300 5600 400 0 50 0 0 0\n"
        )
        # total1 = 6650, idle1 = 5300; total2 = 7650, idle2 = 6000
        # delta_total = 1000, delta_idle = 700 -> busy = 300 -> 30.0%
        self.assertEqual(sample1, (6650, 5300))
        self.assertEqual(sample2, (7650, 6000))
        self.assertEqual(rc._compute_cpu_percent(sample1, sample2), 30.0)
        self.assertEqual(rc._compute_cpu_percent(sample1, sample1), 0.0)
        self.assertIsNone(rc._compute_cpu_percent(None, sample2))

    def test_parse_proc_meminfo_with_available(self):
        text = (
            "MemTotal:       16000000 kB\n"
            "MemFree:         2000000 kB\n"
            "MemAvailable:    6000000 kB\n"
            "Buffers:          500000 kB\n"
            "Cached:          3500000 kB\n"
            "SwapTotal:       4000000 kB\n"
            "SwapFree:        3000000 kB\n"
        )
        mem = rc._parse_proc_meminfo(text)
        self.assertEqual(mem["totalBytes"], 16000000 * 1024)
        self.assertEqual(mem["availableBytes"], 6000000 * 1024)
        self.assertEqual(mem["usedBytes"], 10000000 * 1024)
        self.assertEqual(mem["percent"], 62.5)
        self.assertEqual(mem["swapTotalBytes"], 4000000 * 1024)
        self.assertEqual(mem["swapUsedBytes"], 1000000 * 1024)
        self.assertEqual(mem["swapPercent"], 25.0)

    def test_parse_proc_meminfo_fallback_without_available(self):
        text = (
            "MemTotal:       10000 kB\n"
            "MemFree:         1000 kB\n"
            "Buffers:         1000 kB\n"
            "Cached:          3000 kB\n"
        )
        mem = rc._parse_proc_meminfo(text)
        self.assertEqual(mem["usedBytes"], 5000 * 1024)
        self.assertEqual(mem["percent"], 50.0)
        self.assertEqual(mem["swapTotalBytes"], 0)
        self.assertEqual(mem["swapPercent"], 0.0)

    def test_parse_ps_processes_sorts_and_filters(self):
        ps_text = (
            "  100 kworker/0:1     0.0     0\n"
            "  101 ps              5.0  4096\n"
            "  200 python3        42.5 512000\n"
            "  201 node           12.3 1024000\n"
            "  202 Web Content    25.0 256000\n"
            "  203 claude          3.0 128000\n"
        )
        top_cpu, top_mem = rc._parse_ps_processes(ps_text, limit=2)
        self.assertEqual([p["name"] for p in top_cpu], ["python3", "Web Content"])
        self.assertEqual(top_cpu[0]["cpuPercent"], 42.5)
        self.assertEqual([p["name"] for p in top_mem], ["node", "python3"])
        self.assertEqual(top_mem[0]["memoryBytes"], 1024000 * 1024)

    def test_bridge_system_stats_shape(self):
        bridge = object.__new__(rc.Bridge)
        bridge.clock = lambda: 1700000000.0
        stats = bridge.system_stats(limit=3)
        self.assertIsInstance(stats["hostname"], str)
        self.assertIn("cpu", stats)
        self.assertGreaterEqual(stats["cpu"]["cores"], 1)
        self.assertIn("memory", stats)
        self.assertGreater(stats["memory"]["totalBytes"], 0)
        self.assertIsInstance(stats["disks"], list)
        self.assertTrue(any(d["mount"] == "/" for d in stats["disks"]))
        self.assertLessEqual(len(stats["topCpu"]), 3)
        self.assertLessEqual(len(stats["topMemory"]), 3)
        self.assertEqual(stats["collectedAt"], 1700000000000)


if __name__ == "__main__":
    unittest.main()
