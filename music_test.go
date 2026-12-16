package main

import (
	"bytes"
	"encoding/base64"
	"image"
	"image/jpeg"
	"math"
	"strings"
	"testing"
	"time"
)

func TestMusicArtworkExchange(t *testing.T) {
	// 同一设备的同一首歌只传一次图片，不同浏览器独立获取，切歌必须清除。
	f := newHTTPFixture(t, "pairing")
	device := f.register()
	screen, _ := f.pair(device, "iPad")
	song := musicTestSnapshot()
	song["layout"], song["appleStyleEnabled"], song["album"] = "full", true, "专辑"
	upload := func() Object {
		return httpObject(t, f.call("POST", "/api/device/exchange", Object{"music": song}, device, 200))
	}
	read := func() Object {
		return httpObject(t, f.call("GET", "/api/music", nil, screen, 200))
	}
	if upload()["requestArtwork"] != song["trackId"] {
		t.Fatal("中继没有请求当前曲目封面")
	}
	cover := func(size int) string {
		var buf bytes.Buffer
		if err := jpeg.Encode(&buf, image.NewGray(image.Rect(0, 0, size, size)), nil); err != nil {
			t.Fatal(err)
		}
		return base64.StdEncoding.EncodeToString(buf.Bytes())
	}
	for _, invalid := range []any{"https://example.org/photo", "AAAA", 1, strings.Repeat("A", 196612), cover(641)} {
		song["artwork"] = invalid
		if _, err := validateMusic(song); err == nil {
			t.Fatal("拒绝非 JPEG、过大和远程资源")
		}
	}
	art := cover(640)
	song["artwork"] = art
	if upload()["requestArtwork"] != nil || read()["artwork"] != art || read()["album"] != "专辑" {
		t.Fatal("首次读取没有得到完整专辑信息")
	}
	delete(song, "artwork")
	screen["X-Music-Artwork"] = song["trackId"].(string)
	if upload()["requestArtwork"] != nil || read()["artwork"] != nil {
		t.Fatal("同曲目重复传图")
	}
	delete(screen, "X-Music-Artwork")
	if read()["artwork"] != art {
		t.Fatal("单个网页省略图片不能清除其他网页的封面")
	}
	song["trackId"] = strings.Repeat("b", 64)
	if upload()["requestArtwork"] != song["trackId"] || read()["artwork"] != nil {
		t.Fatal("切歌后保留了上一首封面")
	}
	song["layout"] = "priority"
	if upload()["requestArtwork"] != song["trackId"] || read()["appleStyleEnabled"] != true {
		t.Fatal("音乐优先开启样式后应请求缺失的封面")
	}
	song["artwork"] = art
	if upload()["requestArtwork"] != nil || read()["artwork"] != art || read()["layout"] != "priority" {
		t.Fatal("音乐优先未保留封面或布局")
	}
	song["appleStyleEnabled"] = false
	if upload()["requestArtwork"] != nil || read()["artwork"] != nil || read()["album"] != nil {
		t.Fatal("音乐优先关闭样式必须清除封面和专辑")
	}
	song["layout"], song["appleStyleEnabled"] = "standard", true
	if upload()["requestArtwork"] != nil || read()["artwork"] != nil || read()["appleStyleEnabled"] == true {
		t.Fatal("简洁样式保留了 Apple Music 的封面")
	}
	delete(song, "artwork")
	song["modernStyleEnabled"], song["seekSupported"], song["skipSeconds"] = true, true, 15
	if upload()["requestArtwork"] != song["trackId"] {
		t.Fatal("现代样式没有请求当前曲目的封面")
	}
	song["artwork"] = art
	upload()
	delete(song, "artwork")
	song["backgroundEnabled"] = true
	if upload()["requestArtwork"] != nil {
		t.Fatal("现代样式不应重复请求同曲封面")
	}
	modern := read()
	if modern["modernStyleEnabled"] != true || modern["backgroundEnabled"] != true || modern["artwork"] != art || modern["seekSupported"] != nil ||
		modern["skipSeconds"] != nil || modern["album"] != nil {
		t.Fatal("现代样式应只复用封面，不开放定位或附加专辑名")
	}
	song["modernStyleEnabled"] = false
	if upload()["requestArtwork"] != nil || read()["artwork"] != nil || read()["backgroundEnabled"] != false {
		t.Fatal("切回简洁没有立即清除封面和背景色")
	}
	song["modernStyleEnabled"] = true
	song["artwork"] = "https://example.org/photo"
	if _, err := validateMusic(song); err == nil {
		t.Fatal("现代样式不能使用外部封面地址")
	}
	song["layout"], song["appleStyleEnabled"] = "full", false
	if upload()["requestArtwork"] != nil || read()["artwork"] != nil || read()["modernStyleEnabled"] == true {
		t.Fatal("关闭样式后仍在传图")
	}
	song["appleStyleEnabled"] = "true"
	if _, err := validateMusic(song); err == nil {
		t.Fatal("样式开关必须为布尔值")
	}
}

func musicTestSnapshot() Object {
	return Object{"state": "ready", "trackId": strings.Repeat("a", 64), "title": "测试歌曲", "artist": "歌手", "source": "播放器",
		"playing": true, "position": float64(10), "duration": float64(120), "lyricsState": "ready",
		"lines": []any{Object{"time": float64(0), "text": "第一句"}, Object{"time": float64(20), "text": "第二句"}}}
}

func TestMusicValidation(t *testing.T) {
	invalid := []Object{
		{"modernStyleEnabled": 1}, {"modernStyleEnabled": "true"},
		{"position": math.NaN()}, {"duration": math.Inf(1)}, {"playing": 1}, {"enabled": "true"}, {"title": strings.Repeat("中", 301)},
		{"lines": []any{Object{"time": float64(-1), "text": "bad"}}},
		{"lines": []any{Object{"time": float64(2), "text": "a"}, Object{"time": float64(1), "text": "b"}}},
		{"trackId": strings.Repeat("A", 64)}, {"lyricsState": "unknown"}, {"lines": nil},
	}
	for _, change := range invalid {
		value := musicTestSnapshot()
		for key, item := range change {
			value[key] = item
		}
		if _, err := validateMusic(value); err == nil {
			t.Errorf("invalid snapshot accepted: %v", change)
		}
	}
	for _, state := range []string{"ready", "idle", "unavailable", "offline"} {
		for _, layout := range []string{"standard", "priority", "full"} {
			value := musicTestSnapshot()
			value["state"], value["layout"], value["private"] = state, layout, "must-not-leak"
			clean, err := validateMusic(value)
			if err != nil || clean["layout"] != layout {
				t.Fatalf("valid state/layout rejected: %v, %v", clean, err)
			}
			if _, exists := clean["private"]; exists {
				t.Fatal("unlisted field leaked")
			}
			if state != "ready" {
				if _, exists := clean["lines"]; exists {
					t.Fatal("idle snapshot retained old lyrics")
				}
			}
		}
		for _, layout := range []any{nil, true, 1, []any{}, Object{}, "", "unknown", " full"} {
			value := musicTestSnapshot()
			value["state"], value["layout"] = state, layout
			if _, err := validateMusic(value); err == nil {
				t.Errorf("invalid layout accepted in %s", state)
			}
		}
	}
	value := musicTestSnapshot()
	value["title"] = strings.Repeat("中", 300)
	clean, err := validateMusic(value)
	if err != nil || clean["layout"] != "standard" || clean["translationEnabled"] != false || clean["phoneticEnabled"] != false {
		t.Fatalf("legacy snapshot or Unicode boundary rejected: %v", err)
	}
}

func TestMusicBackgroundEnabled(t *testing.T) {
	for _, test := range []struct {
		layout, style string
		allowed       bool
	}{
		{"standard", "modernStyleEnabled", true},
		{"standard", "appleStyleEnabled", false},
		{"priority", "appleStyleEnabled", true},
		{"priority", "modernStyleEnabled", false},
		{"full", "appleStyleEnabled", false},
	} {
		song := musicTestSnapshot()
		song["layout"], song[test.style] = test.layout, true
		if clean, err := validateMusic(song); err != nil || clean["backgroundEnabled"] != false {
			t.Fatalf("旧版未传背景色开关时应默认关闭，得到 %v %v", clean, err)
		}
		for _, enabled := range []bool{true, false} {
			song["backgroundEnabled"] = enabled
			clean, err := validateMusic(song)
			if err != nil || clean["backgroundEnabled"] != (test.allowed && enabled) {
				t.Errorf("%s %s 背景色开关 %v 处理错误，得到 %v %v", test.layout, test.style, enabled, clean, err)
			}
		}
	}

	m := NewMusic()
	if err := m.Put(Object{"state": "idle", "modernStyleEnabled": true, "backgroundEnabled": true}); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	m.received = time.Now().Add(-9 * time.Second)
	m.mu.Unlock()
	if offline := m.Get(); offline["state"] != "offline" || offline["backgroundEnabled"] != true {
		t.Fatalf("断线后丢失背景色开关 %v", offline)
	}
}

func TestMusicLyricVariantsValidationAndRoundTrip(t *testing.T) {
	for _, translationEnabled := range []bool{false, true} {
		for _, phoneticEnabled := range []bool{false, true} {
			m := NewMusic()
			value := musicTestSnapshot()
			value["translationEnabled"], value["phoneticEnabled"] = translationEnabled, phoneticEnabled
			value["lines"] = []any{Object{"time": 2, "text": "原文", "translation": "译文", "phonetic": "jyut6 man4", "private": "must-not-leak"}}
			if err := m.Put(value); err != nil {
				t.Fatal(err)
			}
			got := m.Get()
			if got["translationEnabled"] != translationEnabled || got["phoneticEnabled"] != phoneticEnabled {
				t.Fatalf("lyric display flags changed: %v", got)
			}
			line := got["lines"].([]any)[0].(Object)
			if len(line) != 4 || line["text"] != "原文" || line["translation"] != "译文" || line["phonetic"] != "jyut6 man4" {
				t.Fatalf("lyric variants were dropped or private fields leaked: %v", line)
			}
		}
	}
	for _, field := range []string{"translation", "phonetic"} {
		for _, invalid := range []any{nil, true, 1, []any{}, Object{}, strings.Repeat("中", 301)} {
			value := musicTestSnapshot()
			value["lines"] = []any{Object{"time": 0, "text": "原文", field: invalid}}
			if _, err := validateMusic(value); err == nil {
				t.Errorf("invalid %s accepted: %v", field, invalid)
			}
		}
		for _, valid := range []string{"", strings.Repeat("中", 300)} {
			value := musicTestSnapshot()
			value["lines"] = []any{Object{"time": 0, "text": "原文", field: valid}}
			clean, err := validateMusic(value)
			if err != nil || clean["lines"].([]any)[0].(Object)[field] != valid {
				t.Errorf("valid %s Unicode boundary rejected: %v", field, err)
			}
		}
	}
	for _, state := range []string{"ready", "idle", "unavailable", "offline"} {
		for _, field := range []string{"translationEnabled", "phoneticEnabled", "backgroundEnabled"} {
			for _, invalid := range []any{nil, "true", 1, []any{}, Object{}} {
				value := musicTestSnapshot()
				value["state"], value[field] = state, invalid
				if _, err := validateMusic(value); err == nil {
					t.Errorf("invalid %s accepted in %s: %v", field, state, invalid)
				}
			}
		}
		value := musicTestSnapshot()
		value["state"], value["translationEnabled"], value["phoneticEnabled"] = state, true, true
		clean, err := validateMusic(value)
		if err != nil || clean["translationEnabled"] != true || clean["phoneticEnabled"] != true {
			t.Fatalf("display flags lost in %s: %v %v", state, clean, err)
		}
		if state != "ready" && (clean["lines"] != nil || clean["title"] != nil) {
			t.Fatalf("non-ready state retained old song: %v", clean)
		}
	}
}

func TestMusicProgressAndOfflineLayout(t *testing.T) {
	m := NewMusic()
	value := musicTestSnapshot()
	value["enabled"], value["layout"] = false, "full"
	value["translationEnabled"], value["phoneticEnabled"] = true, true
	if err := m.Put(value); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	m.received = time.Now().Add(-2 * time.Second)
	m.mu.Unlock()
	position := m.Get()["position"].(float64)
	if position < 12 || position > 12.5 {
		t.Fatalf("incorrect playing position: %v", position)
	}
	m.mu.Lock()
	m.received = time.Now().Add(-9 * time.Second)
	m.mu.Unlock()
	offline := m.Get()
	if len(offline) != 6 || offline["state"] != "offline" || offline["enabled"] != false || offline["layout"] != "full" ||
		offline["translationEnabled"] != true || offline["phoneticEnabled"] != true || offline["backgroundEnabled"] != false {
		t.Fatalf("offline retained song data or lost display settings: %v", offline)
	}
	value["playing"] = false
	if err := m.Put(value); err != nil {
		t.Fatal(err)
	}
	if m.Get()["position"] != float64(10) {
		t.Fatal("paused progress changed")
	}
}

func TestMusicSkipSeconds(t *testing.T) {
	song := musicTestSnapshot()
	song["layout"], song["appleStyleEnabled"], song["seekSupported"] = "priority", true, true
	for _, seconds := range []float64{5, 15, 30} {
		song["skipSeconds"] = seconds
		if snapshot, err := validateMusic(song); err != nil || snapshot["skipSeconds"] != seconds {
			t.Fatalf("未保留快退快进秒数 %v", seconds)
		}
	}
	for _, invalid := range []any{nil, true, "15", 0, 5.5, 10, math.Inf(1)} {
		song["skipSeconds"] = invalid
		if _, err := validateMusic(song); err == nil {
			t.Fatalf("接受了非法跳转秒数 %v", invalid)
		}
	}
	song["skipSeconds"] = 15
	for _, key := range []string{"seekSupported", "appleStyleEnabled", "skipSeconds"} {
		previous := song[key]
		delete(song, key)
		if snapshot, err := validateMusic(song); err != nil || snapshot["skipSeconds"] != nil {
			t.Fatalf("缺少 %s 时不能开启快退快进", key)
		}
		song[key] = previous
	}
}

func TestMusicSeek(t *testing.T) {
	m := NewMusic()
	song := musicTestSnapshot()
	song["layout"], song["appleStyleEnabled"] = "full", true
	seek := Object{"action": "seek", "trackId": song["trackId"], "position": 10.5}
	if err := m.Put(song); err != nil {
		t.Fatal(err)
	}
	if reply, err := m.Control(seek); err != nil || reply["ok"] != false {
		t.Fatal("旧版设备不能定位")
	}
	song["seekSupported"] = true
	if err := m.Put(song); err != nil {
		t.Fatal(err)
	}
	for _, invalid := range []any{nil, true, "1", -1, math.NaN(), math.Inf(1), 86400} {
		seek["position"] = invalid
		if _, err := m.Control(seek); err == nil {
			t.Fatalf("非法位置被接受 %v", invalid)
		}
	}
	seek["position"] = song["duration"]
	if reply, err := m.Control(seek); err != nil || reply["ok"] != false {
		t.Fatal("不允许定位到下一首")
	}
	seek["position"] = 0
	done := make(chan Object, 1)
	go func() { result, _ := m.Control(seek); done <- result }()
	cmd := m.PendingControl(time.Second)
	if cmd["position"] != 0.0 || cmd["action"] != "seek" {
		t.Fatal("定位到开头时不能丢失零值")
	}
	if err := m.Acknowledge(Object{"requestId": cmd["requestId"], "ok": true}); err != nil || (<-done)["ok"] != true {
		t.Fatal("定位回执未送达")
	}
}

func TestMusicCommandDeliveryAndAcknowledgement(t *testing.T) {
	m := NewMusic()
	if err := m.Put(musicTestSnapshot()); err != nil {
		t.Fatal(err)
	}
	results := make(chan Object, 1)
	errors := make(chan error, 1)
	go func() {
		result, err := m.Control(Object{"action": "pause", "trackId": strings.Repeat("a", 64)})
		results <- result
		errors <- err
	}()
	command := m.PendingControl(time.Second)
	if command == nil || command["action"] != "pause" {
		t.Fatal("upload did not wake for command")
	}
	busy, err := m.Control(Object{"action": "pause", "trackId": strings.Repeat("a", 64)})
	if err != nil || busy["error"] != "unavailable" {
		t.Fatalf("concurrent command was accepted: %v, %v", busy, err)
	}
	if err := m.Acknowledge(Object{"requestId": "wrong-id", "ok": true}); err != nil {
		t.Fatal(err)
	}
	if m.PendingControl(0) == nil {
		t.Fatal("unrelated acknowledgement removed command")
	}
	updated := musicTestSnapshot()
	updated["playing"], updated["position"] = false, float64(13)
	if err := m.Put(updated); err != nil {
		t.Fatal(err)
	}
	if err := m.Acknowledge(Object{"requestId": command["requestId"], "ok": true}); err != nil {
		t.Fatal(err)
	}
	select {
	case result := <-results:
		if result["ok"] != true || result["error"] != nil || <-errors != nil {
			t.Fatalf("acknowledgement failed: %v", result)
		}
	case <-time.After(time.Second):
		t.Fatal("acknowledgement did not wake controller")
	}
	if m.PendingControl(0) != nil || m.Get()["position"] != float64(13) || m.Get()["playing"] != false {
		t.Fatal("confirmed state or pending command is incorrect")
	}
	if result, err := m.Control(Object{"action": "next", "trackId": strings.Repeat("b", 64)}); err != nil || result["ok"] != false {
		t.Fatal("changed track accepted old control")
	}
	if _, err := m.Control(Object{"action": "run", "trackId": strings.Repeat("a", 64)}); err == nil {
		t.Fatal("invalid action accepted")
	}
	if err := m.Acknowledge(Object{"requestId": command["requestId"], "ok": 1}); err == nil {
		t.Fatal("non-boolean acknowledgement accepted")
	}
}

func TestMusicExpiredCommandCannotBeDeliveredOrAcknowledged(t *testing.T) {
	m := NewMusic()
	command := &musicCommand{payload: Object{"requestId": "expired", "action": "next"}, expires: time.Now().Add(-time.Second), done: make(chan struct{})}
	m.command = command
	if m.PendingControl(0) != nil {
		t.Fatal("expired command was delivered")
	}
	if err := m.Acknowledge(Object{"requestId": "expired", "ok": true}); err != nil {
		t.Fatal(err)
	}
	if command.result != nil {
		t.Fatal("late acknowledgement accepted")
	}
}
