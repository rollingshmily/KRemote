package daemon

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"time"

	"kremote/internal/g9n9n"
)

func (d *Daemon) buildHTTPHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/status", d.handleStatus)
	mux.HandleFunc("/scan", d.handleScan)
	mux.HandleFunc("/pair", d.handlePair)
	mux.HandleFunc("/connect", d.handleConnect)
	mux.HandleFunc("/disconnect", d.handleDisconnect)
	mux.HandleFunc("/forget", d.handleForget)
	mux.HandleFunc("/cancel", d.handleCancelTask)
	mux.HandleFunc("/config", d.handleConfig)
	mux.HandleFunc("/logs", d.handleLogs)
	mux.HandleFunc("/test/asr", d.handleTestASR)
	mux.HandleFunc("/test/ai", d.handleTestAI)
	mux.HandleFunc("/simulate/key", d.handleSimulateKey)
	mux.HandleFunc("/simulate/voice", d.handleSimulateVoice)
	mux.HandleFunc("/ai/chat", d.handleAIChat)
	mux.HandleFunc("/ai/cancel", d.handleAICancel)
	mux.HandleFunc("/ai/status", d.handleAIStatus)
	return mux
}

func isAsyncReq(r *http.Request) bool {
	return r.URL.Query().Get("async") == "1"
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func (d *Daemon) handleStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	writeJSON(w, http.StatusOK, d.Status())
}

func (d *Daemon) handleCancelTask(w http.ResponseWriter, r *http.Request) {
	d.cancelPendingConnect()
	d.stateMu.Lock()
	if d.busyTask != "" {
		d.busyTask = ""
		ok := false
		d.taskOK = &ok
		d.taskMessage = "已取消当前操作"
	}
	d.stateMu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (d *Daemon) handleScan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost && r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	var req struct {
		DurationMS int `json:"duration_ms"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	dur := 5 * time.Second
	if req.DurationMS > 500 && req.DurationMS <= 20000 {
		dur = time.Duration(req.DurationMS) * time.Millisecond
	}

	if isAsyncReq(r) {
		seq, ok := d.tryBeginAsyncTask("scan", "正在扫描蓝牙遥控器... 请同时按住 G9N9N「返回+主页」3 秒")
		if !ok {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "正在执行上一项蓝牙操作"})
			return
		}
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), dur+3*time.Second)
			defer cancel()
			devs, err := d.Scan(ctx, dur)
			if err != nil {
				d.finishAsyncTask(seq, false, "扫描失败: "+err.Error())
				return
			}
			d.finishAsyncTask(seq, len(devs) > 0, fmt.Sprintf("扫描完成：发现 %d 台蓝牙设备", len(devs)))
		}()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true, "task_seq": seq})
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), dur+2*time.Second)
	defer cancel()
	devs, err := d.Scan(ctx, dur)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": devs})
}

func (d *Daemon) handlePair(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	var req struct {
		Address  string `json:"address"`
		AddrType uint8  `json:"addr_type"`
		Name     string `json:"name"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Address == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "address is required"})
		return
	}

	if isAsyncReq(r) {
		label := req.Name
		if label == "" {
			label = req.Address
		}
		seq, ok := d.tryBeginAsyncTask("pair", "正在配对并订阅 "+label+"...")
		if !ok {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "正在执行上一项蓝牙操作"})
			return
		}
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 22*time.Second)
			defer cancel()
			if err := d.PairDevice(ctx, req.Address, req.AddrType, req.Name); err != nil {
				d.finishAsyncTask(seq, false, "配对失败: "+err.Error())
				return
			}
			d.finishAsyncTask(seq, true, "配对成功！按键与语音通道已就绪")
		}()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true, "task_seq": seq})
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	if err := d.PairDevice(ctx, req.Address, req.AddrType, req.Name); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "status": d.Status()})
}

func (d *Daemon) handleConnect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	var req struct {
		Address  string `json:"address"`
		AddrType uint8  `json:"addr_type"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)

	if isAsyncReq(r) {
		seq, ok := d.tryBeginAsyncTask("connect", "正在等待遥控器响应... 请按一下遥控器任意键唤醒它")
		if !ok {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "正在执行上一项蓝牙操作"})
			return
		}
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
			defer cancel()
			if err := d.ConnectDevice(ctx, req.Address, req.AddrType); err != nil {
				d.finishAsyncTask(seq, false, "未连上遥控器（请按遥控器任意键即可后台秒连）")
				return
			}
			d.finishAsyncTask(seq, true, "遥控器连接成功！")
		}()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true, "task_seq": seq})
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	if err := d.ConnectDevice(ctx, req.Address, req.AddrType); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "status": d.Status()})
}

func (d *Daemon) handleDisconnect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	if isAsyncReq(r) {
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			d.DisconnectActive(ctx, true)
		}()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	d.DisconnectActive(ctx, true)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (d *Daemon) handleForget(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	var req struct {
		Address string `json:"address"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	if isAsyncReq(r) {
		seq, ok := d.tryBeginAsyncTask("forget", "正在移除配对记录...")
		if !ok {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "正在执行上一项蓝牙操作"})
			return
		}
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if err := d.ForgetDevice(ctx, req.Address); err != nil {
				d.finishAsyncTask(seq, false, "移除失败: "+err.Error())
				return
			}
			d.finishAsyncTask(seq, true, "已移除该遥控器配对记录")
		}()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true, "task_seq": seq})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	if err := d.ForgetDevice(ctx, req.Address); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (d *Daemon) handleConfig(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		writeJSON(w, http.StatusOK, d.GetConfig())
	case http.MethodPost:
		incoming := d.GetConfig()
		if err := json.NewDecoder(r.Body).Decode(&incoming); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		if err := d.UpdateConfig(incoming); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "config": d.GetConfig()})
	default:
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
	}
}

func (d *Daemon) handleLogs(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"lines": d.Logs()})
}

func (d *Daemon) handleTestASR(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	if isAsyncReq(r) {
		seq, ok := d.tryBeginAsyncTask("test_asr", "正在发送测试音频校验 ASR 接口...")
		if !ok {
			writeJSON(w, http.StatusConflict, map[string]any{"ok": false, "error": "正在执行上一项操作"})
			return
		}
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
			defer cancel()
			_, elapsedMS, err := d.TestASR(ctx)
			if err != nil {
				d.finishAsyncTask(seq, false, "接口测试失败: "+err.Error())
				return
			}
			d.finishAsyncTask(seq, true, fmt.Sprintf("语音接口连通正常！响应耗时 %d ms", elapsedMS))
		}()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true, "task_seq": seq})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	text, elapsedMS, err := d.TestASR(ctx)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": err.Error(), "elapsed_ms": elapsedMS})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "text": text, "elapsed_ms": elapsedMS})
}

func (d *Daemon) handleSimulateKey(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	var req struct {
		Button  string `json:"button"`
		Gesture string `json:"gesture"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Button == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "button is required"})
		return
	}
	g := g9n9n.Gesture(req.Gesture)
	if g == "" {
		g = g9n9n.GestureClick
	}
	// Dispatch asynchronously on koQueue so KOReader's single-threaded Lua caller never deadlocks waiting on 8766!
	if isAsyncReq(r) {
		d.enqueueKO(func() {
			_ = d.TriggerMappedAction(g9n9n.Button(req.Button), g)
		})
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true})
		return
	}
	if err := d.TriggerMappedAction(g9n9n.Button(req.Button), g); err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (d *Daemon) handleSimulateVoice(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
		return
	}
	var req struct {
		Text string `json:"text"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Text == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "text is required"})
		return
	}
	if isAsyncReq(r) {
		d.enqueueKO(func() {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			_ = d.koClient().SendVoiceText(ctx, req.Text, 1200, 0)
		})
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "async": true})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
	defer cancel()
	if err := d.koClient().SendVoiceText(ctx, req.Text, 1200, 0); err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
