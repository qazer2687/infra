// Command fern-status-api exposes host and cluster status for the Glance
// rack dashboard on fern.
//
// Endpoints (all GET):
//
//	/healthz           liveness probe
//	/system            CPU, memory, temperatures, disks, network, uptime
//	/alerts            cluster health: Flux, pods, Longhorn, node, backup
//	/backups           last fern-backup run, schedule, retention/check status
//	/aircraft          ADS-B aircraft with bearing/distance from the receiver
//	/radar             standalone ADS-B radar page (touch compass rose)
//	/extension/radar   Glance extension widget embedding /radar in an iframe
//
// Runs as a root systemd service on the host: reads /proc, /sys hwmon, the
// k3s kubeconfig (via kubectl, which must be in PATH) and the backup status
// file written by fern-backup. The API is unauthenticated; the NixOS
// firewall only exposes it on the LAN/tailnet.
//
// Configuration is via environment variables — see loadConfig().
package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"math"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

//go:embed radar.html
var radarHTML string

//go:embed radar-page.html
var radarPageHTML string

type config struct {
	addr       string
	lat        float64
	lon        float64
	rangeNm    float64
	azimuth    float64
	kubeconfig string
	ultraNS    string
	ultraSvc   string
	backupFile string
	apiBase    string
}

func envStr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func envFloat(key string, def float64) float64 {
	if v := os.Getenv(key); v != "" {
		if f, err := strconv.ParseFloat(v, 64); err == nil {
			return f
		}
		slog.Warn("invalid float env, using default", "key", key, "value", v, "default", def)
	}
	return def
}

func loadConfig() config {
	return config{
		addr:       envStr("STATUS_API_ADDR", ":8787"),
		lat:        envFloat("STATUS_API_LAT", 50.967941),
		lon:        envFloat("STATUS_API_LON", 0.085831),
		rangeNm:    envFloat("STATUS_API_RANGE_NM", 150),
		azimuth:    envFloat("STATUS_API_AZIMUTH", 207),
		kubeconfig: envStr("STATUS_API_KUBECONFIG", "/etc/rancher/k3s/k3s.yaml"),
		ultraNS:    envStr("STATUS_API_ULTRAFEEDER_NS", "radio"),
		ultraSvc:   envStr("STATUS_API_ULTRAFEEDER_SVC", "ultrafeeder"),
		backupFile: envStr("STATUS_API_BACKUP_STATUS_FILE", "/mnt/storage/data/.backup-status.json"),
		apiBase:    envStr("STATUS_API_API_BASE", "https://status-api.qazer.org"),
	}
}

// ---------------------------------------------------------------------------
// TTL cache
// ---------------------------------------------------------------------------

type cacheEntry struct {
	val any
	exp time.Time
}

type cache struct {
	mu      sync.Mutex
	entries map[string]cacheEntry
}

func newCache() *cache { return &cache{entries: map[string]cacheEntry{}} }

func (c *cache) get(key string, ttl time.Duration, fn func() (any, error)) (any, error) {
	c.mu.Lock()
	if e, ok := c.entries[key]; ok && time.Now().Before(e.exp) {
		c.mu.Unlock()
		return e.val, nil
	}
	c.mu.Unlock()

	v, err := fn()
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	c.entries[key] = cacheEntry{val: v, exp: time.Now().Add(ttl)}
	c.mu.Unlock()
	return v, nil
}

// ---------------------------------------------------------------------------
// kubectl / systemctl / journalctl helpers
// ---------------------------------------------------------------------------

func (cfg *config) kubectl(ctx context.Context, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "kubectl", args...)
	env := make([]string, 0, len(os.Environ())+1)
	for _, e := range os.Environ() {
		if !strings.HasPrefix(e, "KUBECONFIG=") {
			env = append(env, e)
		}
	}
	cmd.Env = append(env, "KUBECONFIG="+cfg.kubeconfig)
	return cmd.Output()
}

func sh(ctx context.Context, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, name, args...).Output()
}

// ---------------------------------------------------------------------------
// formatting helpers
// ---------------------------------------------------------------------------

func humanBytes(b float64) string {
	if b <= 0 {
		return "—"
	}
	units := []string{"B", "KiB", "MiB", "GiB", "TiB", "PiB"}
	i := 0
	for b >= 1024 && i < len(units)-1 {
		b /= 1024
		i++
	}
	if i <= 1 {
		return fmt.Sprintf("%.0f %s", b, units[i])
	}
	return fmt.Sprintf("%.1f %s", b, units[i])
}

func humanDuration(d time.Duration) string {
	if d <= 0 {
		return "—"
	}
	s := int64(d.Seconds())
	if s < 60 {
		return fmt.Sprintf("%ds", s)
	}
	if s < 3600 {
		return fmt.Sprintf("%dm %ds", s/60, s%60)
	}
	if s < 86400 {
		return fmt.Sprintf("%dh %dm", s/3600, (s%3600)/60)
	}
	return fmt.Sprintf("%dd %dh", s/86400, (s%86400)/3600)
}

func commaInt(n int) string {
	s := strconv.Itoa(n)
	neg := strings.HasPrefix(s, "-")
	if neg {
		s = s[1:]
	}
	var out []byte
	for i, r := range []byte(s) {
		if i > 0 && (len(s)-i)%3 == 0 {
			out = append(out, ',')
		}
		out = append(out, r)
	}
	if neg {
		return "-" + string(out)
	}
	return string(out)
}

func truncate(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) <= n {
		return s
	}
	return s[:n-1] + "…"
}

// parseSystemdTime accepts either raw microseconds (epoch) or the
// human-readable format systemctl show uses for time properties.
func parseSystemdTime(v string) (time.Time, error) {
	if us, err := strconv.ParseInt(v, 10, 64); err == nil && us > 0 {
		return time.UnixMicro(us), nil
	}
	for _, layout := range []string{
		"Mon 2006-01-02 15:04:05 MST",
		"2006-01-02 15:04:05 MST",
		time.RFC3339,
	} {
		if t, err := time.ParseInLocation(layout, v, time.Local); err == nil {
			return t, nil
		}
	}
	return time.Time{}, fmt.Errorf("unparseable time %q", v)
}

var arrows8 = [8]string{"↑", "↗", "→", "↘", "↓", "↙", "←", "↖"}

func arrowFor(bearingDeg float64) string {
	idx := int(math.Round(bearingDeg/45)) % 8
	if idx < 0 {
		idx += 8
	}
	return arrows8[idx]
}

// ---------------------------------------------------------------------------
// system sampling (background goroutine for CPU/net deltas)
// ---------------------------------------------------------------------------

type ifaceSnapshot struct {
	iface   string
	rxPS    uint64
	txPS    uint64
	rxTotal uint64
	txTotal uint64
}

type cpuJiffies struct{ total, idle uint64 }

type sysSampler struct {
	mu       sync.Mutex
	cpuPct   float64
	ifaces   []ifaceSnapshot
	prevCPU  *cpuJiffies
	prevNet  map[string][2]uint64
	firstNet bool
}

func skippedIface(name string) bool {
	for _, p := range []string{"lo", "veth", "cali", "kube", "lxc", "docker", "br-", "flannel", "cni", "tunl", "ipvs", "nerdctl", "vxlan", "gretap", "erspan", "dummy", "teql", "sit", "gre"} {
		if strings.HasPrefix(name, p) {
			return true
		}
	}
	return false
}

func readCPUJiffies() (cpuJiffies, error) {
	data, err := os.ReadFile("/proc/stat")
	if err != nil {
		return cpuJiffies{}, err
	}
	for _, line := range strings.Split(string(data), "\n") {
		if !strings.HasPrefix(line, "cpu ") {
			continue
		}
		f := strings.Fields(line)[1:]
		var j cpuJiffies
		for i, v := range f {
			n, err := strconv.ParseUint(v, 10, 64)
			if err != nil {
				continue
			}
			j.total += n
			if i == 3 || i == 4 { // idle + iowait
				j.idle += n
			}
		}
		return j, nil
	}
	return cpuJiffies{}, fmt.Errorf("no cpu line in /proc/stat")
}

func readNetDev() (map[string][2]uint64, error) {
	data, err := os.ReadFile("/proc/net/dev")
	if err != nil {
		return nil, err
	}
	out := map[string][2]uint64{}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if !strings.Contains(line, ":") {
			continue
		}
		parts := strings.SplitN(line, ":", 2)
		name := strings.TrimSpace(parts[0])
		if name == "" || skippedIface(name) {
			continue
		}
		f := strings.Fields(parts[1])
		if len(f) < 9 {
			continue
		}
		rx, _ := strconv.ParseUint(f[0], 10, 64)
		tx, _ := strconv.ParseUint(f[8], 10, 64)
		out[name] = [2]uint64{rx, tx}
	}
	return out, nil
}

func (s *sysSampler) loop() {
	for {
		if cur, err := readCPUJiffies(); err == nil {
			s.mu.Lock()
			if s.prevCPU != nil && cur.total > s.prevCPU.total {
				dTotal := float64(cur.total - s.prevCPU.total)
				dIdle := float64(cur.idle - s.prevCPU.idle)
				if dIdle > dTotal {
					dIdle = dTotal
				}
				s.cpuPct = (1 - dIdle/dTotal) * 100
			}
			s.prevCPU = &cur
			s.mu.Unlock()
		}
		if cur, err := readNetDev(); err == nil {
			s.mu.Lock()
			var ifaces []ifaceSnapshot
			for name, v := range cur {
				var rxPS, txPS uint64
				if s.firstNet {
					if prev, ok := s.prevNet[name]; ok {
						if v[0] >= prev[0] {
							rxPS = v[0] - prev[0]
						}
						if v[1] >= prev[1] {
							txPS = v[1] - prev[1]
						}
					}
				}
				ifaces = append(ifaces, ifaceSnapshot{
					iface: name, rxPS: rxPS / 2, txPS: txPS / 2, rxTotal: v[0], txTotal: v[1],
				})
			}
			sort.Slice(ifaces, func(i, j int) bool {
				li := ifaces[i].rxTotal + ifaces[i].txTotal
				lj := ifaces[j].rxTotal + ifaces[j].txTotal
				if li == lj {
					return ifaces[i].iface < ifaces[j].iface
				}
				return li > lj
			})
			s.ifaces = ifaces
			s.prevNet = cur
			s.firstNet = true
			s.mu.Unlock()
		}
		time.Sleep(2 * time.Second)
	}
}

func readLoadAvg() [3]float64 {
	data, err := os.ReadFile("/proc/loadavg")
	if err != nil {
		return [3]float64{}
	}
	f := strings.Fields(string(data))
	var out [3]float64
	for i := 0; i < 3 && i < len(f); i++ {
		out[i], _ = strconv.ParseFloat(f[i], 64)
	}
	return out
}

func readUptime() time.Duration {
	data, err := os.ReadFile("/proc/uptime")
	if err != nil {
		return 0
	}
	f := strings.Fields(string(data))
	if len(f) == 0 {
		return 0
	}
	sec, _ := strconv.ParseFloat(f[0], 64)
	return time.Duration(sec * float64(time.Second))
}

func readMemInfo() (total, available uint64, ok bool) {
	data, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return 0, 0, false
	}
	for _, line := range strings.Split(string(data), "\n") {
		f := strings.Fields(line)
		if len(f) < 2 {
			continue
		}
		v, err := strconv.ParseUint(f[1], 10, 64)
		if err != nil {
			continue
		}
		switch f[0] {
		case "MemTotal:":
			total = v * 1024
		case "MemAvailable:":
			available = v * 1024
		}
	}
	return total, available, total > 0
}

// readTemps scans hwmon and returns map[logicalName]celsius.
func readTemps() map[string]float64 {
	out := map[string]float64{}
	readTemp := func(dir, sensor string) (float64, bool) {
		raw, err := os.ReadFile(filepath.Join(dir, sensor+"_input"))
		if err != nil {
			return 0, false
		}
		milli, err := strconv.ParseFloat(strings.TrimSpace(string(raw)), 64)
		if err != nil {
			return 0, false
		}
		return milli / 1000, true
	}
	hwmons, _ := filepath.Glob("/sys/class/hwmon/hwmon*")
	for _, dir := range hwmons {
		nameRaw, err := os.ReadFile(filepath.Join(dir, "name"))
		if err != nil {
			continue
		}
		name := strings.TrimSpace(string(nameRaw))
		switch {
		case name == "k10temp" || name == "coretemp" || name == "k8temp":
			if t, ok := readTemp(dir, "temp1"); ok {
				out["cpu"] = t
			}
		case name == "amdgpu":
			if t, ok := readTemp(dir, "temp1"); ok {
				out["gpu"] = t
			} else if t, ok := readTemp(dir, "temp2"); ok {
				out["gpu"] = t
			}
		case strings.HasPrefix(name, "nvme"):
			if _, exists := out["nvme"]; !exists {
				if t, ok := readTemp(dir, "temp1"); ok {
					out["nvme"] = t
				}
			}
		case name == "acpitz" || name == "acpi":
			if t, ok := readTemp(dir, "temp1"); ok {
				out["acpi"] = t
			}
		}
	}
	if len(out) == 0 {
		// Fallback: raw thermal zones.
		zones, _ := filepath.Glob("/sys/class/thermal/thermal_zone*")
		for _, z := range zones {
			typRaw, err := os.ReadFile(filepath.Join(z, "type"))
			if err != nil {
				continue
			}
			raw, err := os.ReadFile(filepath.Join(z, "temp"))
			if err != nil {
				continue
			}
			val, err := strconv.ParseFloat(strings.TrimSpace(string(raw)), 64)
			if err != nil {
				continue
			}
			if val > 1000 {
				val /= 1000
			}
			key := strings.ToLower(strings.TrimSpace(string(typRaw)))
			if _, exists := out[key]; !exists {
				out[key] = val
			}
		}
	}
	return out
}

type diskInfo struct {
	mount   string
	usedPct float64
	detail  string
}

func readDisks() []diskInfo {
	var out []diskInfo
	for _, m := range []string{"/", "/mnt/storage"} {
		var st syscall.Statfs_t
		if err := syscall.Statfs(m, &st); err != nil {
			continue
		}
		blockSize := uint64(st.Frsize)
		if blockSize == 0 {
			blockSize = uint64(st.Bsize)
		}
		total := st.Blocks * blockSize
		avail := st.Bavail * blockSize
		if total == 0 {
			continue
		}
		used := total - avail
		out = append(out, diskInfo{
			mount:   m,
			usedPct: float64(used) / float64(total) * 100,
			detail:  humanBytes(float64(used)) + " / " + humanBytes(float64(total)),
		})
	}
	return out
}

var numCPUOnce sync.Once
var numCPUVal int

func numCPU() int {
	numCPUOnce.Do(func() {
		n := 1
		if data, err := os.ReadFile("/proc/cpuinfo"); err == nil {
			if c := strings.Count(string(data), "processor"); c > 0 {
				n = c
			}
		}
		numCPUVal = n
	})
	return numCPUVal
}

// ---------------------------------------------------------------------------
// alerts
// ---------------------------------------------------------------------------

type alertItem struct {
	Sev  string `json:"sev"`
	Src  string `json:"src"`
	Name string `json:"name"`
	Msg  string `json:"msg"`
}

type condition struct {
	Type    string `json:"type"`
	Status  string `json:"status"`
	Message string `json:"message"`
}

type fluxObjectList struct {
	Items []struct {
		Metadata struct {
			Name      string `json:"name"`
			Namespace string `json:"namespace"`
		} `json:"metadata"`
		Status struct {
			Conditions []condition `json:"conditions"`
		} `json:"status"`
	} `json:"items"`
}

type podList struct {
	Items []struct {
		Metadata struct {
			Name              string `json:"name"`
			Namespace         string `json:"namespace"`
			CreationTimestamp string `json:"creationTimestamp"`
		} `json:"metadata"`
		Status struct {
			Phase             string `json:"phase"`
			ContainerStatuses []struct {
				RestartCount int `json:"restartCount"`
				State        struct {
					Waiting struct {
						Reason string `json:"reason"`
					} `json:"waiting"`
				} `json:"state"`
				LastState struct {
					Terminated struct {
						Reason     string `json:"reason"`
						FinishedAt string `json:"finishedAt"`
					} `json:"terminated"`
				} `json:"lastState"`
			} `json:"containerStatuses"`
		} `json:"status"`
	} `json:"items"`
}

type nodeObjectList struct {
	Items []struct {
		Metadata struct {
			Name string `json:"name"`
		} `json:"metadata"`
		Status struct {
			Conditions []condition `json:"conditions"`
		} `json:"status"`
	} `json:"items"`
}

type longhornVolumeList struct {
	Items []struct {
		Metadata struct {
			Name string `json:"name"`
		} `json:"metadata"`
		Status struct {
			Robustness string `json:"robustness"`
		} `json:"status"`
	} `json:"items"`
}

var alertNamespaces = map[string]bool{
	"apps": true, "media": true, "radio": true, "infra": true,
	"longhorn-system": true, "flux-system": true, "cert-manager": true,
}

var badWaitingReasons = map[string]bool{
	"CrashLoopBackOff":           true,
	"ImagePullBackOff":           true,
	"ErrImagePull":               true,
	"CreateContainerConfigError": true,
	"CreateContainerError":       true,
	"InvalidImageName":           true,
	"RunContainerError":          true,
}

func (cfg *config) collectAlerts(ctx context.Context) []alertItem {
	var items []alertItem
	add := func(sev, src, name, msg string) {
		items = append(items, alertItem{Sev: sev, Src: src, Name: name, Msg: truncate(msg, 160)})
	}

	// Flux Kustomizations + HelmReleases.
	for _, res := range []struct{ kind, label string }{
		{"kustomizations.kustomize.toolkit.fluxcd.io", "flux-kustomize"},
		{"helmreleases.helm.toolkit.fluxcd.io", "flux-helm"},
	} {
		out, err := cfg.kubectl(ctx, "get", res.kind, "-A", "-o", "json")
		if err != nil {
			add("warn", res.label, "query", "kubectl failed: "+err.Error())
			continue
		}
		var list fluxObjectList
		if err := json.Unmarshal(out, &list); err != nil {
			add("warn", res.label, "query", "parse failed: "+err.Error())
			continue
		}
		for _, it := range list.Items {
			ready := ""
			for _, c := range it.Status.Conditions {
				if c.Type == "Ready" {
					ready = c.Status
					if c.Status != "True" && c.Message != "" {
						add("error", res.label, it.Metadata.Namespace+"/"+it.Metadata.Name, c.Message)
					}
				}
			}
			if ready == "" {
				add("warn", res.label, it.Metadata.Namespace+"/"+it.Metadata.Name, "no Ready condition")
			}
		}
	}

	// Pods.
	out, err := cfg.kubectl(ctx, "get", "pods", "-A", "-o", "json")
	if err != nil {
		add("warn", "pods", "query", "kubectl failed: "+err.Error())
	} else {
		var list podList
		if err := json.Unmarshal(out, &list); err == nil {
			for _, it := range list.Items {
				ns, name := it.Metadata.Namespace, it.Metadata.Name
				if !alertNamespaces[ns] {
					continue
				}
				if it.Status.Phase == "Succeeded" || it.Status.Phase == "Completed" {
					continue
				}
				if it.Status.Phase == "Failed" {
					add("error", "pods", ns+"/"+name, "phase Failed")
					continue
				}
				if it.Status.Phase == "Pending" {
					if ts, err := time.Parse(time.RFC3339, it.Metadata.CreationTimestamp); err == nil && time.Since(ts) > 10*time.Minute {
						add("warn", "pods", ns+"/"+name, "Pending for "+humanDuration(time.Since(ts)))
					}
					continue
				}
				for _, cs := range it.Status.ContainerStatuses {
					if cs.State.Waiting.Reason != "" && badWaitingReasons[cs.State.Waiting.Reason] {
						add("error", "pods", ns+"/"+name, cs.State.Waiting.Reason)
					}
					// Only surface restarts that happened recently — restartCount
					// is a lifetime counter and would alert forever.
					if cs.RestartCount >= 5 && cs.LastState.Terminated.FinishedAt != "" {
						if ts, err := time.Parse(time.RFC3339, cs.LastState.Terminated.FinishedAt); err == nil && time.Since(ts) < 24*time.Hour {
							reason := cs.LastState.Terminated.Reason
							if reason == "" {
								reason = "unknown"
							}
							add("warn", "pods", ns+"/"+name, fmt.Sprintf("%d restarts, last %s ago (%s)", cs.RestartCount, humanDuration(time.Since(ts)), reason))
						}
					}
				}
			}
		}
	}

	// Longhorn volumes.
	out, err = cfg.kubectl(ctx, "get", "volumes.longhorn.io", "-n", "longhorn-system", "-o", "json")
	if err != nil {
		add("warn", "longhorn", "query", "kubectl failed: "+err.Error())
	} else {
		var list longhornVolumeList
		if err := json.Unmarshal(out, &list); err == nil {
			for _, it := range list.Items {
				if it.Status.Robustness != "" && it.Status.Robustness != "healthy" {
					add("error", "longhorn", it.Metadata.Name, "robustness="+it.Status.Robustness)
				}
			}
		}
	}

	// Nodes.
	out, err = cfg.kubectl(ctx, "get", "nodes", "-o", "json")
	if err != nil {
		add("warn", "nodes", "query", "kubectl failed: "+err.Error())
	} else {
		var list nodeObjectList
		if err := json.Unmarshal(out, &list); err == nil {
			for _, it := range list.Items {
				for _, c := range it.Status.Conditions {
					switch {
					case c.Type == "Ready" && c.Status != "True":
						add("error", "nodes", it.Metadata.Name, "NotReady: "+c.Message)
					case (c.Type == "MemoryPressure" || c.Type == "DiskPressure" || c.Type == "PIDPressure") && c.Status == "True":
						add("warn", "nodes", it.Metadata.Name, c.Type)
					}
				}
			}
		}
	}

	// Last backup outcome (status file written by backup.sh).
	raw, err := os.ReadFile(cfg.backupFile)
	if err != nil {
		add("warn", "backup", "fern-backup", "no status file ("+filepath.Base(cfg.backupFile)+")")
	} else {
		var st struct {
			Status     string `json:"status"`
			Reason     string `json:"reason"`
			FinishedAt string `json:"finished_at"`
		}
		if err := json.Unmarshal(raw, &st); err == nil {
			switch st.Status {
			case "failure":
				add("error", "backup", "fern-backup", st.Reason)
			case "running":
				add("warn", "backup", "fern-backup", "run in progress or stale 'running' marker")
			}
			if ts, err := time.Parse(time.RFC3339, st.FinishedAt); err == nil && st.Status == "success" && time.Since(ts) > 26*time.Hour {
				add("warn", "backup", "fern-backup", "last successful run older than 26h")
			}
		}
	}

	if len(items) > 25 {
		items = items[:25]
	}
	return items
}

// ---------------------------------------------------------------------------
// backups
// ---------------------------------------------------------------------------

func unitStatus(ctx context.Context, unit string) map[string]any {
	out := map[string]any{"result": "—", "at": ""}
	if raw, err := sh(ctx, "systemctl", "show", unit, "-p", "Result", "-p", "ExecMainStatus"); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			k, v, ok := strings.Cut(line, "=")
			if !ok {
				continue
			}
			switch k {
			case "Result":
				if v != "" && v != "N/A" {
					out["result"] = v
				}
			case "ExecMainStatus":
				if v != "" && v != "0" && v != "N/A" {
					out["result"] = fmt.Sprintf("exit %s", v)
				}
			}
		}
	}
	if jraw, err := sh(ctx, "journalctl", "-o", "json", "-n", "1", "-u", unit); err == nil {
		var rec struct {
			RealtimeTimestamp string `json:"__REALTIME_TIMESTAMP"`
		}
		if json.Unmarshal(jraw, &rec) == nil && rec.RealtimeTimestamp != "" {
			if us, err := strconv.ParseInt(rec.RealtimeTimestamp, 10, 64); err == nil {
				out["at"] = time.UnixMicro(us).UTC().Format("Jan 02 15:04")
			}
		}
	}
	return out
}

// ---------------------------------------------------------------------------
// aircraft (ADS-B)
// ---------------------------------------------------------------------------

type adsbAircraft struct {
	Hex     string   `json:"hex"`
	Flight  string   `json:"flight"`
	Type    string   `json:"t"`
	Reg     string   `json:"r"`
	AltBaro any      `json:"alt_baro"`
	GS      *float64 `json:"gs"`
	Track   *float64 `json:"track"`
	Lat     *float64 `json:"lat"`
	Lon     *float64 `json:"lon"`
	Squawk  string   `json:"squawk"`
	SeenPos *float64 `json:"seen_pos"`
}

type aircraftOut struct {
	Cs     string  `json:"cs"`
	Hex    string  `json:"hex"`
	Type   string  `json:"type"`
	Reg    string  `json:"reg"`
	Alt    string  `json:"alt"`
	AltFt  int     `json:"alt_ft"`
	GS     string  `json:"gs"`
	Track  string  `json:"track"`
	Brg    string  `json:"brg"`
	Arrow  string  `json:"arrow"`
	Dist   string  `json:"dist"`
	DistNm float64 `json:"dist_nm"`
	BrgDeg float64 `json:"brg_deg"`
	Sqk    string  `json:"sqk"`
	Age    string  `json:"age"`
}

const earthRadiusNm = 3440.065

func haversineNm(lat1, lon1, lat2, lon2 float64) float64 {
	const d2r = math.Pi / 180
	φ1, φ2 := lat1*d2r, lat2*d2r
	dφ := (lat2 - lat1) * d2r
	dλ := (lon2 - lon1) * d2r
	a := math.Sin(dφ/2)*math.Sin(dφ/2) + math.Cos(φ1)*math.Cos(φ2)*math.Sin(dλ/2)*math.Sin(dλ/2)
	c := 2 * math.Atan2(math.Sqrt(a), math.Sqrt(1-a))
	return earthRadiusNm * c
}

func bearingDeg(lat1, lon1, lat2, lon2 float64) float64 {
	const d2r = math.Pi / 180
	φ1, φ2 := lat1*d2r, lat2*d2r
	dλ := (lon2 - lon1) * d2r
	y := math.Sin(dλ) * math.Cos(φ2)
	x := math.Cos(φ1)*math.Sin(φ2) - math.Sin(φ1)*math.Cos(φ2)*math.Cos(dλ)
	θ := math.Atan2(y, x) / d2r
	return math.Mod(θ+360, 360)
}

// ---------------------------------------------------------------------------
// radar extension widget
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// HTTP plumbing
// ---------------------------------------------------------------------------

type server struct {
	cfg         config
	sampler     *sysSampler
	alertCache  *cache
	backupCache *cache
	ipCache     *cache
	adsbCache   *cache
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(v)
}

func writeError(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

type statusRecorder struct {
	http.ResponseWriter
	code int
}

func (sr *statusRecorder) WriteHeader(code int) {
	sr.code = code
	sr.ResponseWriter.WriteHeader(code)
}

func logging(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, code: http.StatusOK}
		next.ServeHTTP(rec, r)
		slog.Info("request", "method", r.Method, "path", r.URL.Path, "status", rec.code, "dur", time.Since(start).Round(time.Millisecond))
	})
}

func cors(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Methods", "GET, OPTIONS")
		w.Header().Set("Access-Control-Allow-Headers", "*")
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		next.ServeHTTP(w, r)
	})
}

// ---------------------------------------------------------------------------
// handlers
// ---------------------------------------------------------------------------

func (s *server) handleSystem(w http.ResponseWriter, r *http.Request) {
	s.sampler.mu.Lock()
	cpuPct := s.sampler.cpuPct
	ifaces := append([]ifaceSnapshot(nil), s.sampler.ifaces...)
	s.sampler.mu.Unlock()

	load := readLoadAvg()
	memTotal, memAvail, memOK := readMemInfo()
	temps := readTemps()
	disks := readDisks()

	tempStr := func(key string) string {
		if t, ok := temps[key]; ok {
			return fmt.Sprintf("%.0f°C", t)
		}
		return "—"
	}

	memUsedPct := 0.0
	memDetail := "—"
	if memOK {
		used := memTotal - memAvail
		memUsedPct = float64(used) / float64(memTotal) * 100
		memDetail = humanBytes(float64(used)) + " / " + humanBytes(float64(memTotal))
	}

	netOut := make([]map[string]any, 0, len(ifaces))
	for _, i := range ifaces {
		netOut = append(netOut, map[string]any{
			"iface":    i.iface,
			"rx":       humanBytes(float64(i.rxPS)) + "/s",
			"tx":       humanBytes(float64(i.txPS)) + "/s",
			"rx_total": humanBytes(float64(i.rxTotal)),
			"tx_total": humanBytes(float64(i.txTotal)),
		})
	}

	diskOut := make([]map[string]any, 0, len(disks))
	for _, d := range disks {
		diskOut = append(diskOut, map[string]any{
			"mount":    d.mount,
			"used_pct": math.Round(d.usedPct*10) / 10,
			"detail":   d.detail,
		})
	}

	now := time.Now()
	writeJSON(w, http.StatusOK, map[string]any{
		"updated_at":    now.UTC().Format(time.RFC3339),
		"updated_epoch": now.Unix(),
		"uptime":        humanDuration(readUptime()),
		"cpu_cores":     numCPU(),
		"cpu_usage_pct": math.Round(cpuPct*10) / 10,
		"cpu_usage":     fmt.Sprintf("%.1f%%", cpuPct),
		"cpu_load":      fmt.Sprintf("%.2f %.2f %.2f", load[0], load[1], load[2]),
		"mem_used_pct":  math.Round(memUsedPct*10) / 10,
		"mem_detail":    memDetail,
		"temp_cpu":      tempStr("cpu"),
		"temp_gpu":      tempStr("gpu"),
		"temp_nvme":     tempStr("nvme"),
		"temp_acpi":     tempStr("acpi"),
		"disks":         diskOut,
		"net":           netOut,
	})
}

func (s *server) handleAlerts(w http.ResponseWriter, r *http.Request) {
	val, err := s.alertCache.get("alerts", 30*time.Second, func() (any, error) {
		items := s.cfg.collectAlerts(r.Context())
		ok := true
		for _, it := range items {
			if it.Sev == "error" {
				ok = false
				break
			}
		}
		now := time.Now()
		return map[string]any{
			"ok":            ok,
			"checked_at":    now.UTC().Format(time.RFC3339),
			"checked_epoch": now.Unix(),
			"items":         items,
		}, nil
	})
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, val)
}

func (s *server) handleBackups(w http.ResponseWriter, r *http.Request) {
	cfg := s.cfg
	val, err := s.backupCache.get("backups", 60*time.Second, func() (any, error) {
		ctx := r.Context()
		resp := map[string]any{
			"has_file": false, "status": "unknown", "reason": "", "run_id": "",
			"window_start": "", "finished_at": "", "finished_epoch": 0, "age": "",
			"duration": "—", "duration_seconds": 0, "scanned": "—", "added": "—",
			"files": "—", "destination": "—",
			"next_run": "", "next_in": "",
			"retention_result": "—", "retention_at": "",
			"check_result": "—", "check_at": "",
		}

		if raw, err := os.ReadFile(cfg.backupFile); err == nil {
			var st map[string]any
			if json.Unmarshal(raw, &st) == nil {
				resp["has_file"] = true
				str := func(key, dest string) {
					if v, ok := st[key].(string); ok && v != "" {
						resp[dest] = v
					}
				}
				str("status", "status")
				str("reason", "reason")
				str("run_id", "run_id")
				str("window_start", "window_start")
				str("finished_at", "finished_at")
				str("destination", "destination")
				str("files_summary", "files")
				if v, ok := st["finished_at"].(string); ok {
					if ts, err := time.Parse(time.RFC3339, v); err == nil {
						resp["finished_epoch"] = ts.Unix()
						resp["age"] = humanDuration(time.Since(ts)) + " ago"
					}
				}
				if f, ok := st["duration_seconds"].(float64); ok {
					resp["duration_seconds"] = int64(f)
					resp["duration"] = humanDuration(time.Duration(int64(f)) * time.Second)
				}
				if v, ok := st["scanned_bytes"].(string); ok && v != "" {
					if b, err := strconv.ParseFloat(v, 64); err == nil {
						resp["scanned"] = humanBytes(b)
					}
				}
				if v, ok := st["added_bytes"].(string); ok && v != "" {
					if b, err := strconv.ParseFloat(v, 64); err == nil {
						resp["added"] = humanBytes(b)
					}
				}
			}
		}

		// Next scheduled run.
		if raw, err := sh(ctx, "systemctl", "show", "fern-backup.timer", "-p", "NextElapseUSecRealtime"); err == nil {
			for _, line := range strings.Split(string(raw), "\n") {
				if v, ok := strings.CutPrefix(line, "NextElapseUSecRealtime="); ok {
					if next, err := parseSystemdTime(strings.TrimSpace(v)); err == nil && time.Now().Before(next) {
						resp["next_run"] = next.Local().Format("Jan 02 15:04")
						resp["next_in"] = "in " + humanDuration(time.Until(next))
					}
				}
			}
		}

		ret := unitStatus(ctx, "fern-retention.service")
		resp["retention_result"] = ret["result"]
		resp["retention_at"] = ret["at"]
		chk := unitStatus(ctx, "fern-restic-check.service")
		resp["check_result"] = chk["result"]
		resp["check_at"] = chk["at"]

		return resp, nil
	})
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, val)
}

func (s *server) ultrafeederIP(ctx context.Context) (string, error) {
	val, err := s.ipCache.get("ultra-ip", 10*time.Minute, func() (any, error) {
		out, err := s.cfg.kubectl(ctx, "-n", s.cfg.ultraNS, "get", "svc", s.cfg.ultraSvc, "-o", "jsonpath={.spec.clusterIP}")
		if err != nil {
			return nil, fmt.Errorf("clusterIP lookup: %w", err)
		}
		ip := strings.TrimSpace(string(out))
		if ip == "" || ip == "None" {
			return nil, fmt.Errorf("service %s/%s has no clusterIP", s.cfg.ultraNS, s.cfg.ultraSvc)
		}
		return ip, nil
	})
	if err != nil {
		return "", err
	}
	return val.(string), nil
}

func (s *server) fetchAircraftJSON(ctx context.Context) ([]adsbAircraft, error) {
	ip, err := s.ultrafeederIP(ctx)
	if err != nil {
		return nil, err
	}
	val, err := s.adsbCache.get("aircraft", time.Second, func() (any, error) {
		cctx, cancel := context.WithTimeout(ctx, 4*time.Second)
		defer cancel()
		req, err := http.NewRequestWithContext(cctx, "GET", fmt.Sprintf("http://%s/data/aircraft.json", ip), nil)
		if err != nil {
			return nil, err
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			return nil, fmt.Errorf("fetch aircraft.json: %w", err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return nil, fmt.Errorf("aircraft.json: HTTP %d", resp.StatusCode)
		}
		var parsed struct {
			Aircraft []adsbAircraft `json:"aircraft"`
		}
		if err := json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(&parsed); err != nil {
			return nil, fmt.Errorf("parse aircraft.json: %w", err)
		}
		return parsed.Aircraft, nil
	})
	if err != nil {
		return nil, err
	}
	return val.([]adsbAircraft), nil
}

func (s *server) handleAircraft(w http.ResponseWriter, r *http.Request) {
	cfg := s.cfg
	q := r.URL.Query()
	limit := 40
	if v := q.Get("limit"); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			limit = n
		}
	}
	if limit > 200 {
		limit = 200
	}
	rangeNm := cfg.rangeNm
	if v := q.Get("range"); v != "" {
		if f, err := strconv.ParseFloat(v, 64); err == nil && f > 0 {
			rangeNm = f
		}
	}

	aircraft, err := s.fetchAircraftJSON(r.Context())
	if err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}

	now := time.Now()
	out := []aircraftOut{}
	for _, ac := range aircraft {
		if ac.Lat == nil || ac.Lon == nil {
			continue
		}
		if ac.SeenPos != nil && *ac.SeenPos > 90 {
			continue // position stale
		}
		dist := haversineNm(cfg.lat, cfg.lon, *ac.Lat, *ac.Lon)
		if dist > rangeNm {
			continue
		}
		brg := bearingDeg(cfg.lat, cfg.lon, *ac.Lat, *ac.Lon)

		altFt := 0
		altStr := "—"
		switch v := ac.AltBaro.(type) {
		case float64:
			altFt = int(v)
			altStr = commaInt(altFt) + " ft"
		case string:
			if v == "ground" {
				altStr = "GND"
			}
		}

		cs := strings.ToUpper(strings.TrimSpace(ac.Flight))
		if cs == "" {
			cs = strings.ToUpper(ac.Hex)
		}
		ageStr := "—"
		if ac.SeenPos != nil {
			ageStr = humanDuration(time.Duration(*ac.SeenPos) * time.Second)
		}
		gsStr := "—"
		if ac.GS != nil {
			gsStr = fmt.Sprintf("%.0f kt", *ac.GS)
		}
		trackStr := "—"
		if ac.Track != nil {
			trackStr = fmt.Sprintf("%.0f°", *ac.Track)
		}

		out = append(out, aircraftOut{
			Cs:     cs,
			Hex:    strings.ToLower(ac.Hex),
			Type:   ac.Type,
			Reg:    ac.Reg,
			Alt:    altStr,
			AltFt:  altFt,
			GS:     gsStr,
			Track:  trackStr,
			Brg:    fmt.Sprintf("%03.0f°", brg),
			Arrow:  arrowFor(brg),
			Dist:   fmt.Sprintf("%.1f nm", dist),
			DistNm: math.Round(dist*10) / 10,
			BrgDeg: math.Round(brg),
			Sqk:    ac.Squawk,
			Age:    ageStr,
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].DistNm < out[j].DistNm })
	if len(out) > limit {
		out = out[:limit]
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"generated_at":    now.UTC().Format(time.RFC3339),
		"generated_epoch": now.Unix(),
		"qth":             map[string]float64{"lat": cfg.lat, "lon": cfg.lon},
		"range_nm":        rangeNm,
		"count":           len(out),
		"aircraft":        out,
	})
}

// radarCfg resolves the shared radar query parameters. api "" means
// same-origin (the standalone page fetches /aircraft relatively).
func (s *server) radarCfg(q url.Values) map[string]any {
	azimuth := s.cfg.azimuth
	if v := q.Get("azimuth"); v != "" {
		if f, err := strconv.ParseFloat(v, 64); err == nil {
			azimuth = f
		}
	}
	rangeNm := s.cfg.rangeNm
	if v := q.Get("range"); v != "" {
		if f, err := strconv.ParseFloat(v, 64); err == nil && f > 0 {
			rangeNm = f
		}
	}
	apiBase := s.cfg.apiBase
	if v := q.Get("api"); v != "" {
		apiBase = strings.TrimRight(v, "/")
	}
	return map[string]any{
		"azimuth": azimuth,
		"api":     apiBase,
		"rangeNm": rangeNm,
		"pollMs":  2000,
	}
}

func radarConfigScript(cfg map[string]any) (string, error) {
	b, err := json.Marshal(cfg)
	if err != nil {
		return "", err
	}
	return "window.RADAR_CONFIG = " + string(b) + ";", nil
}

// handleRadarPage serves the standalone radar document. The Glance widget
// embeds it in an iframe: Glance injects widget HTML via innerHTML, so
// inline <script> in an extension widget would never execute — an iframe
// document runs its own scripts.
func (s *server) handleRadarPage(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	cfg := s.radarCfg(q)
	// Same-origin by default: the page is served from this API's host.
	if q.Get("api") == "" {
		cfg["api"] = ""
	}

	script, err := radarConfigScript(cfg)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	body := strings.Replace(radarHTML, "/*RADAR_CONFIG*/", script, 1)
	page := strings.Replace(radarPageHTML, "/*RADAR_BODY*/", body, 1)

	h := w.Header()
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	fmt.Fprint(w, page)
}

// handleRadarExtension returns the Glance extension widget: the radar page
// in an iframe sized to its content (compass + stats). Not frameless — the
// widget gets the standard Glance box (header, background, border) like the
// other widgets. Height is tunable via the `height` query parameter (px).
func (s *server) handleRadarExtension(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	cfg := s.radarCfg(q)

	height := 330
	if v := q.Get("height"); v != "" {
		if f, err := strconv.ParseFloat(v, 64); err == nil && f >= 100 {
			height = int(f)
		}
	}

	src := fmt.Sprintf("%s/radar?azimuth=%s&range=%s",
		cfg["api"],
		url.QueryEscape(fmt.Sprintf("%v", cfg["azimuth"])),
		url.QueryEscape(fmt.Sprintf("%v", cfg["rangeNm"])),
	)

	body := fmt.Sprintf(
		`<iframe src="%s" title="ADS-B radar" loading="eager" style="display:block;width:100%%;height:%dpx;border:0;background:transparent;"></iframe>`,
		src, height,
	)

	h := w.Header()
	h.Set("Widget-Title", "ADS-B Radar")
	h.Set("Widget-Content-Type", "html")
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	fmt.Fprint(w, body)
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "ok\n")
	})
	mux.HandleFunc("GET /system", s.handleSystem)
	mux.HandleFunc("GET /alerts", s.handleAlerts)
	mux.HandleFunc("GET /backups", s.handleBackups)
	mux.HandleFunc("GET /aircraft", s.handleAircraft)
	mux.HandleFunc("GET /radar", s.handleRadarPage)
	mux.HandleFunc("GET /extension/radar", s.handleRadarExtension)
	return cors(logging(mux))
}

func main() {
	cfg := loadConfig()
	s := &server{
		cfg:         cfg,
		sampler:     &sysSampler{},
		alertCache:  newCache(),
		backupCache: newCache(),
		ipCache:     newCache(),
		adsbCache:   newCache(),
	}
	go s.sampler.loop()

	srv := &http.Server{
		Addr:              cfg.addr,
		Handler:           s.routes(),
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
	slog.Info("fern-status-api listening", "addr", cfg.addr, "qth", fmt.Sprintf("%.6f,%.6f", cfg.lat, cfg.lon), "azimuth", cfg.azimuth)
	if err := srv.ListenAndServe(); err != nil {
		slog.Error("server failed", "error", err)
		os.Exit(1)
	}
}
