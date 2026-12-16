package main

import (
	"bytes"
	"encoding/base64"
	"image/jpeg"
	"math"
	"regexp"
	"sync"
	"time"
	"unicode/utf8"
)

var trackIDPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

// 只根据校验过的当前样式决定是否接收、复用或请求封面。
func musicNeedsArtwork(song Object) bool {
	return song["enabled"] != false && (song["appleStyleEnabled"] == true || song["modernStyleEnabled"] == true)
}

func validateMusic(value any) (Object, error) {
	input, ok := value.(map[string]any)
	if !ok {
		return nil, fail(400, "invalid_request")
	}
	state, _ := input["state"].(string)
	if state != "idle" && state != "ready" && state != "unavailable" && state != "offline" {
		return nil, fail(400, "invalid_request")
	}
	layout := "standard"
	if raw, exists := input["layout"]; exists {
		layout, ok = raw.(string)
		if !ok {
			return nil, fail(400, "invalid_request")
		}
	}
	if layout != "standard" && layout != "priority" && layout != "full" {
		return nil, fail(400, "invalid_request")
	}
	result := Object{"state": state, "layout": layout, "translationEnabled": false, "phoneticEnabled": false}
	if raw, exists := input["appleStyleEnabled"]; exists {
		flag, ok := raw.(bool)
		if !ok {
			return nil, fail(400, "invalid_request")
		}
		result["appleStyleEnabled"] = (layout == "full" || layout == "priority") && flag
	}
	if raw, exists := input["modernStyleEnabled"]; exists {
		flag, ok := raw.(bool)
		if !ok {
			return nil, fail(400, "invalid_request")
		}
		result["modernStyleEnabled"] = layout == "standard" && flag
	}
	for _, key := range []string{"enabled", "translationEnabled", "phoneticEnabled", "backgroundEnabled"} {
		if raw, exists := input[key]; exists {
			if _, ok := raw.(bool); !ok {
				return nil, fail(400, "invalid_request")
			}
			result[key] = raw
		}
	}
	// 旧版未传时默认关闭。全屏 Apple Music 的背景由网页固定显示，不受此开关控制。
	result["backgroundEnabled"] = result["backgroundEnabled"] == true &&
		(result["modernStyleEnabled"] == true || (layout == "priority" && result["appleStyleEnabled"] == true))
	if state != "ready" {
		return result, nil
	}
	for _, key := range []string{"title", "artist", "source", "lyricsState"} {
		text, ok := input[key].(string)
		if !ok || utf8.RuneCountInString(text) > 300 {
			return nil, fail(400, "invalid_request")
		}
		result[key] = text
	}
	lyrics := result["lyricsState"].(string)
	if lyrics != "ready" && lyrics != "loading" && lyrics != "missing" && lyrics != "error" {
		return nil, fail(400, "invalid_request")
	}
	playing, ok := input["playing"].(bool)
	if !ok {
		return nil, fail(400, "invalid_request")
	}
	result["playing"] = playing
	trackID := ""
	if raw, exists := input["trackId"]; exists {
		trackID, ok = raw.(string)
		if !ok {
			return nil, fail(400, "invalid_request")
		}
	}
	if trackID != "" && !trackIDPattern.MatchString(trackID) {
		return nil, fail(400, "invalid_request")
	}
	result["trackId"] = trackID
	// 标准布局的现代样式只复用封面，不额外开放定位能力。
	if result["appleStyleEnabled"] == true && result["enabled"] != false {
		// 新网页也会连接旧版 Mac，仅在设备明确支持时开放定位操作。
		if raw, exists := input["seekSupported"]; exists {
			supported, ok := raw.(bool)
			if !ok {
				return nil, fail(400, "invalid_request")
			}
			result["seekSupported"] = supported
		}
		// 快退与快进复用进度定位。旧版设备没有秒数字段时维持原来的控制栏。
		if raw, exists := input["skipSeconds"]; exists && result["seekSupported"] == true {
			seconds, ok := number(raw)
			if !ok || (seconds != 5 && seconds != 15 && seconds != 30) {
				return nil, fail(400, "invalid_request")
			}
			result["skipSeconds"] = seconds
		}
		if raw, exists := input["album"]; exists {
			album, ok := raw.(string)
			if !ok || utf8.RuneCountInString(album) > 300 {
				return nil, fail(400, "invalid_request")
			}
			result["album"] = album
		}
	}
	if musicNeedsArtwork(result) {
		if raw, exists := input["artwork"]; exists {
			encoded, ok := raw.(string)
			if !ok || len(encoded) > 196608 || trackID == "" {
				return nil, fail(400, "invalid_request")
			}
			data, err := base64.StdEncoding.Strict().DecodeString(encoded)
			if err != nil {
				return nil, fail(400, "invalid_request")
			}
			info, err := jpeg.DecodeConfig(bytes.NewReader(data))
			if err != nil || info.Width > 640 || info.Height > 640 || info.Width < 1 || info.Height < 1 {
				return nil, fail(400, "invalid_request")
			}
			result["artwork"] = encoded
		}
	}
	for _, key := range []string{"position", "duration"} {
		n, ok := number(input[key])
		if !ok || math.IsNaN(n) || math.IsInf(n, 0) || n < 0 || n > 86400 {
			return nil, fail(400, "invalid_request")
		}
		result[key] = n
	}
	lines, ok := input["lines"].([]any)
	if !ok || len(lines) > 1000 {
		return nil, fail(400, "invalid_request")
	}
	clean := make([]any, 0, len(lines))
	previous := -1.0
	for _, raw := range lines {
		line, ok := raw.(map[string]any)
		if !ok {
			return nil, fail(400, "invalid_request")
		}
		stamp, numeric := number(line["time"])
		text, textual := line["text"].(string)
		if !numeric || math.IsNaN(stamp) || math.IsInf(stamp, 0) || stamp < 0 || stamp < previous || stamp > 86400 || !textual || utf8.RuneCountInString(text) > 300 {
			return nil, fail(400, "invalid_request")
		}
		cleanLine := Object{"time": stamp, "text": text}
		// 翻译与注音是可选文本；仍按白名单校验，不能借歌词透传其他本机数据。
		for _, key := range []string{"translation", "phonetic"} {
			if raw, exists := line[key]; exists {
				text, ok := raw.(string)
				if !ok || utf8.RuneCountInString(text) > 300 {
					return nil, fail(400, "invalid_request")
				}
				cleanLine[key] = text
			}
		}
		clean = append(clean, cleanLine)
		previous = stamp
	}
	result["lines"] = clean
	return result, nil
}

type musicCommand struct {
	payload Object
	expires time.Time
	result  *bool
	done    chan struct{}
}

type Music struct {
	mu       sync.Mutex
	snapshot Object
	received time.Time
	command  *musicCommand
	changed  chan struct{}
}

func NewMusic() *Music { return &Music{changed: make(chan struct{})} }

func (m *Music) notifyLocked() {
	close(m.changed)
	m.changed = make(chan struct{})
}

func (m *Music) Put(value Object) error {
	clean, err := validateMusic(value)
	if err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.snapshot, m.received = clean, time.Now()
	return nil
}

func (m *Music) Get() Object {
	m.mu.Lock()
	defer m.mu.Unlock()
	age := time.Since(m.received).Seconds()
	if m.snapshot == nil || age > 8 {
		result := Object{"state": "offline", "layout": "standard", "translationEnabled": false, "phoneticEnabled": false, "backgroundEnabled": false}
		// 断线只保留布局和开关，不继续展示或推演旧歌曲。
		if m.snapshot != nil {
			result["layout"] = m.snapshot["layout"]
			for _, key := range []string{"enabled", "translationEnabled", "phoneticEnabled", "appleStyleEnabled", "modernStyleEnabled", "backgroundEnabled"} {
				if value, exists := m.snapshot[key]; exists {
					result[key] = value
				}
			}
		}
		return result
	}
	result := clone(m.snapshot)
	if result["state"] == "ready" && result["playing"] == true {
		result["position"] = math.Min(result["duration"].(float64), result["position"].(float64)+age)
	}
	return result
}

// 配对和旧版中继共用参数白名单。只转发歌曲内的秒数，不透传网页提交的其他字段。
func musicControlPayload(value Object) (Object, error) {
	action, _ := value["action"].(string)
	track, _ := value["trackId"].(string)
	if !oneOf(action, "previous", "replay", "play", "pause", "next", "seek", "seekPlay") || !trackIDPattern.MatchString(track) {
		return nil, fail(400, "invalid_command")
	}
	payload := Object{"action": action, "trackId": track}
	if action == "seek" || action == "seekPlay" {
		position, ok := number(value["position"])
		if !ok || position < 0 || position >= 86400 {
			return nil, fail(400, "invalid_command")
		}
		payload["position"] = position
	}
	return payload, nil
}

func musicTargetMatches(song, payload Object) bool {
	if song["state"] != "ready" || song["trackId"] != payload["trackId"] {
		return false
	}
	if position, seek := payload["position"].(float64); seek {
		duration, ok := number(song["duration"])
		return ok && song["seekSupported"] == true && position < duration
	}
	return true
}

func (m *Music) Control(value Object) (Object, error) {
	payload, err := musicControlPayload(value)
	if err != nil {
		return nil, err
	}
	m.mu.Lock()
	if !musicTargetMatches(m.snapshot, payload) || time.Since(m.received) > 8*time.Second || m.command != nil {
		m.mu.Unlock()
		return Object{"ok": false, "error": "unavailable"}, nil
	}
	payload["requestId"] = newID()
	command := &musicCommand{payload: payload, expires: time.Now().Add(8 * time.Second), done: make(chan struct{})}
	m.command = command
	m.notifyLocked()
	m.mu.Unlock()
	timer := time.NewTimer(time.Until(command.expires))
	defer timer.Stop()
	select {
	case <-command.done:
	case <-timer.C:
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	// 超时即撤销，Mac 恢复连接后不能补执行过期点按。
	if m.command == command {
		m.command = nil
	}
	if command.result != nil && *command.result {
		return Object{"ok": true, "error": nil}, nil
	}
	return Object{"ok": false, "error": "unconfirmed"}, nil
}

func (m *Music) PendingControl(wait time.Duration) Object {
	m.mu.Lock()
	if wait > 0 && m.command == nil {
		changed := m.changed
		m.mu.Unlock()
		timer := time.NewTimer(wait)
		select {
		case <-changed:
		case <-timer.C:
		}
		timer.Stop()
		m.mu.Lock()
	}
	defer m.mu.Unlock()
	if m.command == nil || m.command.result != nil || !time.Now().Before(m.command.expires) {
		return nil
	}
	result := clone(m.command.payload)
	result["expiresIn"] = time.Until(m.command.expires).Seconds()
	return result
}

func (m *Music) Acknowledge(value any) error {
	input, ok := value.(map[string]any)
	if !ok {
		return fail(400, "invalid_request")
	}
	id, idOK := input["requestId"].(string)
	accepted, acceptedOK := input["ok"].(bool)
	if !idOK || !acceptedOK {
		return fail(400, "invalid_request")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.command != nil && m.command.payload["requestId"] == id && m.command.result == nil && time.Now().Before(m.command.expires) {
		m.command.result = &accepted
		close(m.command.done)
	}
	return nil
}
