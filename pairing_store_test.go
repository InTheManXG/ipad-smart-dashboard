package main

import (
	"database/sql"
	"encoding/base64"
	"errors"
	"math"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"
)

func TestPairingFeatureSwitchTypes(t *testing.T) {
	for _, key := range []string{"consoleEnabled", "relayKeysEnabled"} {
		for _, invalid := range []any{nil, 0, 1, "false", Object{}} {
			_, err := cleanStatus(Object{key: invalid})
			pairingError(t, err, 400)
		}
	}
}

func TestPairingDisableCancelsCommands(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		store := newPairingStore(t)
		id := registerPairingDevice(t, store)
		token := pairWeb(t, store, id, "iPad")
		allowPairingControl(t, store, id, token)
		key, action := newID(), newID()
		upload := Object{"status": Object{}, "keys": []any{Object{"id": key, "name": "测试"}},
			"console": []any{Object{"id": action, "name": "应用", "kind": "app", "state": "idle"}}}
		exchange := func(body Object) []any {
			t.Helper()
			response, err := store.Exchange(id, body)
			if err != nil {
				t.Fatal(err)
			}
			return response["commands"].([]any)
		}
		start := func(kind, target string) <-chan error {
			done := make(chan error, 1)
			go func() {
				_, err := store.Command(id, Object{"id": target}, kind, token)
				done <- err
			}()
			synctest.Wait()
			return done
		}
		disabled := func(done <-chan error) {
			t.Helper()
			synctest.Wait()
			select {
			case err := <-done:
				pairingError(t, err, 403)
				if err.Error() != "feature_disabled" {
					t.Fatal("意外的拒绝原因", err)
				}
			default:
				t.Fatal("关闭功能未唤醒正在等待的请求")
			}
		}
		// 额度查询排在尚未下发的控制台操作后面。关闭 Key 应只取消查询。
		exchange(upload)
		console := start("console", action)
		queued := start("usage", key)
		commands := exchange(Object{"status": Object{"relayKeysEnabled": false}})
		disabled(queued)
		if len(commands) != 1 || commands[0].(Object)["kind"] != "console" {
			t.Fatal("关闭 Key 影响控制台指令")
		}
		// 同一批上报的关闭和成功回执，以关闭为准。
		ack := Object{"requestId": commands[0].(Object)["requestId"], "ok": true}
		exchange(Object{"status": Object{"consoleEnabled": false}, "acks": []any{ack}})
		disabled(console)

		exchange(upload)
		console = start("console", action)
		if len(exchange(Object{"status": Object{"consoleEnabled": false}})) != 0 {
			t.Fatal("已关闭的控制台指令不应下发")
		}
		disabled(console)
		usage := start("usage", key)
		command := exchange(Object{"status": Object{"consoleEnabled": false}})[0].(Object)
		exchange(Object{"status": Object{"relayKeysEnabled": false}})
		disabled(usage)
		// 重新开启后，上一轮的迟到回执不能完成新查询。
		exchange(upload)
		usage = start("usage", key)
		ack = Object{"requestId": command["requestId"], "ok": true, "usage": Object{"remaining": 12}}
		exchange(Object{"acks": []any{ack}})
		commands = exchange(upload)
		if len(commands) != 1 || commands[0].(Object)["requestId"] == command["requestId"] {
			t.Fatal("重新开启后应仅下发新请求")
		}
		ack["requestId"] = commands[0].(Object)["requestId"]
		exchange(Object{"acks": []any{ack}})
		if err := <-usage; err != nil {
			t.Fatal(err)
		}
	})
}

func TestConversationCounts(t *testing.T) {
	// 同一任务可同时运行且未读，分类合计可以超过总数。
	counts := Object{"running": 8, "waiting": 2, "done": 3, "error": 0, "private": "omit"}
	input := Object{"conversationsTotal": 10, "conversationCounts": counts}
	status, err := cleanStatus(input)
	if err != nil {
		t.Fatal(err)
	}
	got, ok := status["conversationCounts"].(Object)
	if !ok || len(got) != 4 || got["waiting"] != float64(2) || got["done"] != float64(3) || got["private"] != nil {
		t.Fatal("invalid conversation counts", got)
	}
	for _, invalid := range []any{-1, 1.5, 11, "2", nil, Object{}} {
		counts["waiting"] = invalid
		status, err := cleanStatus(input)
		if err != nil || status["conversationCounts"] != nil {
			t.Fatal("invalid optional counts must fall back to the task list", invalid, err)
		}
	}
}

func TestFullMusicAttention(t *testing.T) {
	// 开关随任务快照传递，不能因缺少计数而丢失，也不能影响原有问题标识。
	for _, flag := range []any{true, false, nil, 1, "true", Object{}} {
		input := Object{"attention": Object{"threadId": "waiting", "title": "待确认", "requestIds": []any{"question"}}}
		if flag != nil {
			input["suppressFullMusicAttention"] = flag
		}
		status, err := cleanStatus(input)
		if err != nil {
			t.Fatal(err)
		}
		_, valid := flag.(bool)
		got, present := status["suppressFullMusicAttention"]
		if present != valid || (valid && got != flag) {
			t.Fatal("全屏音乐开关必须只接收布尔值", flag, got)
		}
		if status["attention"].(Object)["requestIds"].([]any)[0] != "question" {
			t.Fatal("隐藏弹窗不能移除问题标识")
		}
	}
}

func TestAttentionRequestIDs(t *testing.T) {
	// 问题标识可供网页去重，快照白名单仍排除其他字段。
	status, err := cleanStatus(Object{"attention": Object{"threadId": "thread", "title": "任务", "requestIds": []any{"first", "second"}, "private": "omit"}})
	if err != nil {
		t.Fatal(err)
	}
	attention := status["attention"].(Object)
	if ids := attention["requestIds"].([]any); len(ids) != 2 || ids[0] != "first" || attention["private"] != nil {
		t.Fatal("reminder identity was not preserved safely")
	}
	for _, invalid := range []any{"wrong type", []any{""}, []any{12}, []any{strings.Repeat("x", 201)}, make([]any, 65)} {
		_, err := cleanStatus(Object{"attention": Object{"requestIds": invalid}})
		pairingError(t, err, 400)
	}
	if _, err := cleanStatus(Object{"attention": Object{"threadId": "legacy", "title": "旧版"}}); err != nil {
		t.Fatal("legacy snapshots must remain compatible", err)
	}
}

func newPairingStore(t *testing.T) *Store {
	t.Helper()
	store, err := NewStore(filepath.Join(t.TempDir(), "pairing.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { store.Close() })
	return store
}

func registerPairingDevice(t *testing.T, store *Store) string {
	t.Helper()
	id := newID()
	if _, err := store.Register(Object{"deviceId": id, "deviceToken": randomToken()}); err != nil {
		t.Fatal(err)
	}
	return id
}

func pairWeb(t *testing.T, store *Store, id, ua string) string {
	t.Helper()
	code, err := store.Code(id)
	if err != nil {
		t.Fatal(err)
	}
	result, err := store.Complete(Object{"code": code["code"]}, ua)
	if err != nil {
		t.Fatal(err)
	}
	return result["token"].(string)
}

func pairingError(t *testing.T, err error, status int) {
	t.Helper()
	var api *apiError
	if !errors.As(err, &api) || api.Status != status {
		t.Fatalf("expected HTTP %d, got %v", status, err)
	}
}

func allowPairingControl(t *testing.T, store *Store, id, token string) string {
	t.Helper()
	permission, err := store.Permissions(id, token)
	if err != nil {
		t.Fatal(err)
	}
	screen := permission["screenId"].(string)
	if _, err := store.Permission(id, Object{"id": screen, "controlAllowed": true}); err != nil {
		t.Fatal(err)
	}
	return screen
}

func waitPairingPending(t *testing.T, store *Store, id string) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		store.mu.Lock()
		ready := len(store.pending[id]) != 0
		store.mu.Unlock()
		if ready {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("command did not enter pending queue")
}

func TestPairingLegacyDatabaseAndPermissions(t *testing.T) {
	path := filepath.Join(t.TempDir(), "pairing.sqlite")
	db, err := sql.Open("sqlite3", path)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`CREATE TABLE devices (id TEXT PRIMARY KEY, secret TEXT UNIQUE NOT NULL, name TEXT NOT NULL, code TEXT UNIQUE, expires REAL NOT NULL DEFAULT 0, seen REAL NOT NULL);
		CREATE TABLE sessions (secret TEXT PRIMARY KEY, device TEXT NOT NULL, expires REAL NOT NULL);
		CREATE TABLE screens (secret TEXT PRIMARY KEY REFERENCES sessions(secret) ON DELETE CASCADE, id TEXT UNIQUE NOT NULL, remark TEXT NOT NULL DEFAULT '', ua TEXT NOT NULL DEFAULT '', seen REAL NOT NULL DEFAULT 0);`)
	if err != nil {
		t.Fatal(err)
	}
	id, token, deviceToken := newID(), randomToken(), randomToken()
	if _, err = db.Exec("INSERT INTO devices(id,secret,name,seen) VALUES(?,?,?,?)", id, digest(deviceToken), "原设备", nowSeconds()); err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec("INSERT INTO sessions VALUES(?,?,?)", digest(token), id, nowSeconds()+1000); err != nil {
		t.Fatal(err)
	}
	db.Close()
	store, err := NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	if actual, err := store.Authenticate(token, "web", "旧 Safari"); err != nil || actual != id {
		t.Fatalf("legacy session lost: %q %v", actual, err)
	}
	permission, err := store.Permissions(id, token)
	if err != nil || permission["controlAllowed"] != false {
		t.Fatalf("legacy session received control: %v %v", permission, err)
	}
	screen := allowPairingControl(t, store, id, token)
	if _, err = store.Remark(id, Object{"id": screen, "remark": " 办公室 "}); err != nil {
		t.Fatal(err)
	}
	store.Close()
	store, err = NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	permission, err = store.Permissions(id, token)
	if err != nil || permission["controlAllowed"] != true {
		t.Fatalf("explicit control permission lost after restart: %v %v", permission, err)
	}
	screens, err := store.Screens(id)
	if err != nil {
		t.Fatal(err)
	}
	item := screens["screens"].([]any)[0].(Object)
	if item["remark"] != "办公室" || item["ua"] != "旧 Safari" {
		t.Fatalf("screen metadata changed: %v", item)
	}
	var stored string
	if err = store.db.QueryRow("SELECT secret FROM sessions WHERE device=?", id).Scan(&stored); err != nil || stored != digest(token) {
		t.Fatalf("session digest changed: %q %v", stored, err)
	}
	if _, err = store.Leave(token); err != nil {
		t.Fatal(err)
	}
	var count int
	if err = store.db.QueryRow("SELECT COUNT(*) FROM screens").Scan(&count); err != nil || count != 0 {
		t.Fatalf("foreign key cascade failed: count=%d err=%v", count, err)
	}
}

func TestPairingWebInactivityExpiry(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		store := newPairingStore(t)
		id := registerPairingDevice(t, store)
		active := pairWeb(t, store, id, "Safari")
		idle := pairWeb(t, store, id, "Edge")
		screen := allowPairingControl(t, store, id, active)
		if _, err := store.Remark(id, Object{"id": screen, "remark": "办公室"}); err != nil {
			t.Fatal(err)
		}

		// 模拟旧版刚记录过访问，但配对仍按首次签发时间到期。升级后首次访问就应续期。
		const lifetime = 30 * 24 * time.Hour
		time.Sleep(lifetime - time.Minute)
		if _, err := store.db.Exec("UPDATE screens SET seen=? WHERE secret=?", nowSeconds(), digest(active)); err != nil {
			t.Fatal(err)
		}
		if _, err := store.Screens(id); err != nil {
			t.Fatal(err)
		}
		if _, err := store.Authenticate(active, "web", "Safari"); err != nil {
			t.Fatal(err)
		}
		expires := nowSeconds() + lifetime.Seconds()

		// 高频轮询不应每秒改写数据库，原到期时间应保持到下一批续期。
		time.Sleep(time.Second)
		if _, err := store.Authenticate(active, "web", "Safari"); err != nil {
			t.Fatal(err)
		}
		// Mac 拉取列表和同一 Mac 上另一网页的访问都不能延长闲置端的有效期。
		time.Sleep(time.Minute - time.Second)
		_, err := store.Authenticate(idle, "web", "Edge")
		pairingError(t, err, 401)
		list, err := store.Screens(id)
		if err != nil {
			t.Fatal(err)
		}
		screens := list["screens"].([]any)
		if len(screens) != 1 {
			t.Fatalf("应只保留活跃网页，实际为 %d 个", len(screens))
		}
		item := screens[0].(Object)
		if item["id"] != screen || item["expires"] != expires || item["remark"] != "办公室" || item["controlAllowed"] != true {
			t.Fatalf("续期后的配对信息错误：%v", item)
		}

		// 再次跨过旧期限，确认持续访问可以重复续期，且手动踢下线立即生效。
		time.Sleep(lifetime - 2*time.Minute)
		if _, err := store.Authenticate(active, "web", "Safari"); err != nil {
			t.Fatal(err)
		}
		time.Sleep(time.Minute)
		if _, err := store.Kick(id, Object{"id": screen}); err != nil {
			t.Fatal(err)
		}
		_, err = store.Authenticate(active, "web", "Safari")
		pairingError(t, err, 401)
	})
}

func TestPairingCodeSingleUseAndScreenLimit(t *testing.T) {
	store := newPairingStore(t)
	id := registerPairingDevice(t, store)
	code, err := store.Code(id)
	if err != nil {
		t.Fatal(err)
	}
	var group sync.WaitGroup
	results := make(chan error, 2)
	for i := 0; i < 2; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			_, err := store.Complete(Object{"code": strings.ToLower(code["code"].(string))}, "")
			results <- err
		}()
	}
	group.Wait()
	close(results)
	succeeded := 0
	for err := range results {
		if err == nil {
			succeeded++
		} else {
			pairingError(t, err, 401)
		}
	}
	if succeeded != 1 {
		t.Fatalf("pairing code succeeded %d times", succeeded)
	}
	for i := 1; i < 16; i++ {
		pairWeb(t, store, id, "")
	}
	code, err = store.Code(id)
	if err != nil {
		t.Fatal(err)
	}
	_, err = store.Complete(Object{"code": code["code"]}, "")
	pairingError(t, err, 409)
}

func TestPairingRevocationCancelsControlAndIgnoresLateAck(t *testing.T) {
	store := newPairingStore(t)
	id, target := registerPairingDevice(t, store), newID()
	token := pairWeb(t, store, id, "Safari")
	_, err := store.command(id, Object{"threadId": target}, "open", token, time.Millisecond)
	pairingError(t, err, 403)
	screen := allowPairingControl(t, store, id, token)
	other := registerPairingDevice(t, store)
	_, err = store.Permission(other, Object{"id": screen, "controlAllowed": true})
	pairingError(t, err, 404)
	if _, err = store.Exchange(id, Object{"status": Object{"conversations": []any{Object{"threadId": target}}}}); err != nil {
		t.Fatal(err)
	}
	result := make(chan error, 1)
	go func() {
		_, err := store.command(id, Object{"threadId": target}, "open", token, 2*time.Second)
		result <- err
	}()
	waitPairingPending(t, store, id)
	response, err := store.Exchange(id, Object{"status": Object{}})
	if err != nil {
		t.Fatal(err)
	}
	command := response["commands"].([]any)[0].(Object)
	if command["screenId"] != screen {
		t.Fatalf("missing screen identity: %v", command)
	}
	if _, err = store.Permission(id, Object{"id": screen, "controlAllowed": false}); err != nil {
		t.Fatal(err)
	}
	if _, err = store.Exchange(id, Object{"acks": []any{Object{"requestId": command["requestId"], "ok": true}}}); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-result:
		pairingError(t, err, 403)
	case <-time.After(time.Second):
		t.Fatal("permission revocation did not cancel waiting control")
	}
	if _, err = store.Authenticate(token, "web", "Safari"); err != nil {
		t.Fatalf("control revocation must preserve reading: %v", err)
	}
}

func TestPairingKickCancelsOnlyOwnedSession(t *testing.T) {
	store := newPairingStore(t)
	id := registerPairingDevice(t, store)
	first, second := pairWeb(t, store, id, "first"), pairWeb(t, store, id, "second")
	key := newID()
	if _, err := store.Exchange(id, Object{"keys": []any{Object{"id": key, "name": "测试"}}}); err != nil {
		t.Fatal(err)
	}
	permission, err := store.Permissions(id, first)
	if err != nil {
		t.Fatal(err)
	}
	result := make(chan error, 1)
	go func() {
		_, err := store.command(id, Object{"id": key}, "usage", first, 2*time.Second)
		result <- err
	}()
	waitPairingPending(t, store, id)
	if _, err = store.Kick(id, Object{"id": permission["screenId"]}); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-result:
		pairingError(t, err, 401)
	case <-time.After(time.Second):
		t.Fatal("kicked session remained waiting")
	}
	if _, err = store.Authenticate(first, "web", ""); err == nil {
		t.Fatal("kicked token still authenticates")
	}
	if _, err = store.Authenticate(second, "web", "second"); err != nil {
		t.Fatalf("kick affected another session: %v", err)
	}
}

func TestPairingWaitingExchangeAndChannelIsolation(t *testing.T) {
	store := newPairingStore(t)
	id, target := registerPairingDevice(t, store), newID()
	token := pairWeb(t, store, id, "Safari")
	allowPairingControl(t, store, id, token)
	status := Object{"conversations": []any{Object{"threadId": target}}}
	responses, exchangeErrors := make(chan Object, 1), make(chan error, 1)
	go func() {
		response, err := store.Exchange(id, Object{"status": status, "waitForCommand": true})
		responses <- response
		exchangeErrors <- err
	}()
	deadline := time.Now().Add(time.Second)
	for {
		store.mu.Lock()
		ready := store.snapshots[id] != nil
		store.mu.Unlock()
		if ready {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("waiting exchange did not save snapshot")
		}
		time.Sleep(time.Millisecond)
	}
	if _, err := store.Exchange(id, Object{"music": Object{"state": "idle", "enabled": false}}); err != nil {
		t.Fatal(err)
	}
	commandResult := make(chan error, 1)
	go func() {
		_, err := store.command(id, Object{"threadId": target}, "open", token, 2*time.Second)
		commandResult <- err
	}()
	var response Object
	select {
	case response = <-responses:
		if err := <-exchangeErrors; err != nil {
			t.Fatal(err)
		}
	case <-time.After(600 * time.Millisecond):
		t.Fatal("command did not wake waiting exchange promptly")
	}
	commands := response["commands"].([]any)
	if len(commands) != 1 {
		t.Fatalf("expected one command, got %v", commands)
	}
	command := commands[0].(Object)
	response, err := store.Exchange(id, Object{"status": status})
	if err != nil || len(response["commands"].([]any)) != 0 {
		t.Fatalf("command was redelivered: %v %v", response, err)
	}
	if _, err = store.Exchange(id, Object{"acks": []any{Object{"requestId": command["requestId"], "ok": true}}}); err != nil {
		t.Fatal(err)
	}
	if err = <-commandResult; err != nil {
		t.Fatal(err)
	}
	music, err := store.Read(id, "music", "")
	if err != nil || music.(Object)["enabled"] != false {
		t.Fatalf("parallel exchange replaced newer music: %v %v", music, err)
	}
}

func TestPairingReadOnlyUsageQueriesQueue(t *testing.T) {
	store := newPairingStore(t)
	id, key := registerPairingDevice(t, store), newID()
	tokens := []string{pairWeb(t, store, id, "one"), pairWeb(t, store, id, "two")}
	if _, err := store.Exchange(id, Object{"keys": []any{Object{"id": key, "name": "测试"}}}); err != nil {
		t.Fatal(err)
	}
	results := make(chan error, 2)
	for _, token := range tokens {
		go func(token string) {
			value, err := store.command(id, Object{"id": key}, "usage", token, 2*time.Second)
			if err == nil && value["remaining"] != float64(12) {
				err = errors.New("usage result changed")
			}
			results <- err
		}(token)
	}
	completed := 0
	deadline := time.Now().Add(3 * time.Second)
	for completed < 2 && time.Now().Before(deadline) {
		response, err := store.Exchange(id, Object{"status": Object{}})
		if err != nil {
			t.Fatal(err)
		}
		for _, raw := range response["commands"].([]any) {
			command := raw.(Object)
			if _, err = store.Exchange(id, Object{"acks": []any{Object{"requestId": command["requestId"], "ok": true, "usage": Object{"remaining": float64(12)}}}}); err != nil {
				t.Fatal(err)
			}
		}
		select {
		case err := <-results:
			if err != nil {
				t.Fatal(err)
			}
			completed++
		case <-time.After(time.Millisecond):
		}
	}
	if completed != 2 {
		t.Fatal("queued read-only queries did not finish")
	}
}

func TestPairedMusicSeek(t *testing.T) {
	store := newPairingStore(t)
	id := registerPairingDevice(t, store)
	token := pairWeb(t, store, id, "Safari")
	song := musicTestSnapshot()
	song["layout"], song["appleStyleEnabled"], song["seekSupported"] = "priority", true, true
	if _, err := store.Exchange(id, Object{"music": song}); err != nil {
		t.Fatal(err)
	}
	value := Object{"action": "seekPlay", "trackId": song["trackId"], "position": 16.877, "extra": "ignored"}
	_, err := store.Command(id, value, "music", token)
	pairingError(t, err, 403)
	allowPairingControl(t, store, id, token)
	for _, bad := range []Object{{"position": true}, {"position": -1}, {"position": 120.0}, {"trackId": strings.Repeat("b", 64)}} {
		request := clone(value)
		for key, field := range bad {
			request[key] = field
		}
		if _, err := store.command(id, request, "music", token, time.Second); err == nil || len(store.pending[id]) != 0 {
			t.Fatal("过期或无效的定位不能下发")
		}
	}
	done := make(chan error, 1)
	go func() {
		_, err := store.command(id, value, "music", token, time.Second)
		done <- err
	}()
	waitPairingPending(t, store, id)
	response, err := store.Exchange(id, Object{"music": song})
	if err != nil || len(response["commands"].([]any)) != 1 {
		t.Fatal("缺少定位指令", err)
	}
	cmd := response["commands"].([]any)[0].(Object)
	if cmd["position"] != 16.877 || cmd["action"] != "seekPlay" || cmd["extra"] != nil {
		t.Fatal("定位丢失精度或透传了额外字段")
	}
	if _, err = store.Exchange(id, Object{"music": song, "acks": []any{Object{"requestId": cmd["requestId"], "ok": true}}}); err != nil || <-done != nil {
		t.Fatal("缺少定位回执", err)
	}
}

func TestPairingCommandUploadChannelsAndTimeout(t *testing.T) {
	store := newPairingStore(t)
	id, target, action := registerPairingDevice(t, store), newID(), newID()
	token := pairWeb(t, store, id, "Safari")
	allowPairingControl(t, store, id, token)
	song := Object{"state": "ready", "title": "曲目", "artist": "歌手", "source": "播放器", "lyricsState": "ready", "playing": false, "position": float64(1), "duration": float64(10), "lines": []any{}, "trackId": strings.Repeat("a", 64)}
	status := Object{"conversations": []any{Object{"threadId": target}}}
	if _, err := store.Exchange(id, Object{"status": status, "music": song, "console": []any{Object{"id": action, "name": "启动", "kind": "app", "state": "idle"}}}); err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		kind, wrongChannel, rightChannel string
		value                            Object
	}{
		{"music", "status", "music", Object{"action": "play", "trackId": song["trackId"]}},
		{"console", "music", "status", Object{"id": action}},
	} {
		result := make(chan error, 1)
		go func() {
			_, err := store.command(id, test.value, test.kind, token, time.Second)
			result <- err
		}()
		waitPairingPending(t, store, id)
		values := Object{"status": status, "music": song}
		response, err := store.Exchange(id, Object{test.wrongChannel: values[test.wrongChannel]})
		if err != nil || len(response["commands"].([]any)) != 0 {
			t.Fatalf("wrong uploader consumed %s command: %v %v", test.kind, response, err)
		}
		response, err = store.Exchange(id, Object{test.rightChannel: values[test.rightChannel]})
		if err != nil || len(response["commands"].([]any)) != 1 {
			t.Fatalf("matching uploader missed %s command: %v %v", test.kind, response, err)
		}
		command := response["commands"].([]any)[0].(Object)
		if _, err = store.Exchange(id, Object{"acks": []any{Object{"requestId": command["requestId"], "ok": true}}}); err != nil {
			t.Fatal(err)
		}
		if err = <-result; err != nil {
			t.Fatal(err)
		}
	}
	_, err := store.command(id, Object{"threadId": target}, "open", token, 10*time.Millisecond)
	pairingError(t, err, 504)
	response, err := store.Exchange(id, Object{"status": status})
	if err != nil || len(response["commands"].([]any)) != 0 {
		t.Fatalf("expired command was delivered later: %v %v", response, err)
	}
}

func TestPairingSnapshotPrivacyAndFreshness(t *testing.T) {
	store := newPairingStore(t)
	id, action := registerPairingDevice(t, store), newID()
	if _, err := store.Exchange(id, Object{
		"status":  Object{"private": "secret"},
		"music":   Object{"state": "idle", "enabled": false, "layout": "full"},
		"console": []any{Object{"id": action, "name": "脚本", "kind": "script", "state": "idle", "target": "/private/test.sh", "output": "secret"}},
	}); err != nil {
		t.Fatal(err)
	}
	status, err := store.Read(id, "status", "")
	if err != nil || status.(Object)["private"] != nil {
		t.Fatalf("status leaked private field: %v %v", status, err)
	}
	console, err := store.Read(id, "console", "")
	if err != nil {
		t.Fatal(err)
	}
	item := console.([]any)[0].(Object)
	if len(item) != 5 || item["target"] != nil || item["output"] != nil {
		t.Fatalf("console leaked local data: %v", item)
	}
	store.mu.Lock()
	store.snapshots[id].consoleAt = time.Now().Add(-time.Minute)
	store.mu.Unlock()
	if _, err = store.Exchange(id, Object{"music": Object{"state": "idle"}}); err != nil {
		t.Fatal(err)
	}
	_, err = store.Read(id, "console", "")
	pairingError(t, err, 503)
	store.mu.Lock()
	store.snapshots[id].received = time.Now().Add(-time.Minute)
	store.snapshots[id].music = Object{"state": "idle", "enabled": false, "layout": "full"}
	store.mu.Unlock()
	_, err = store.Read(id, "status", "")
	pairingError(t, err, 503)
	music, err := store.Read(id, "music", "")
	if err != nil || music.(Object)["state"] != "offline" || music.(Object)["layout"] != "full" || music.(Object)["enabled"] != false {
		t.Fatalf("offline music lost layout: %v %v", music, err)
	}
}

func TestPairingLyricVariantsPreservedAcrossExchangeAndDisconnect(t *testing.T) {
	store := newPairingStore(t)
	id := registerPairingDevice(t, store)
	song := musicTestSnapshot()
	song["translationEnabled"], song["phoneticEnabled"] = true, true
	song["layout"], song["appleStyleEnabled"], song["backgroundEnabled"] = "priority", true, true
	song["lines"] = []any{Object{"time": 0, "text": "原文", "translation": "译文", "phonetic": "jyut6 man4", "private": "must-not-leak"}}
	if _, err := store.Exchange(id, Object{"music": song}); err != nil {
		t.Fatal(err)
	}
	// 任务与音乐来自不同上传循环，后续只上传任务不能清掉歌词开关或注音。
	if _, err := store.Exchange(id, Object{"status": Object{}}); err != nil {
		t.Fatal(err)
	}
	value, err := store.Read(id, "music", "")
	if err != nil {
		t.Fatal(err)
	}
	music := value.(Object)
	line := music["lines"].([]any)[0].(Object)
	if music["translationEnabled"] != true || music["phoneticEnabled"] != true || len(line) != 4 || line["translation"] != "译文" || line["phonetic"] != "jyut6 man4" {
		t.Fatalf("pairing exchange lost lyric variants or leaked fields: %v", music)
	}
	store.mu.Lock()
	store.snapshots[id].received = time.Now().Add(-time.Minute)
	store.mu.Unlock()
	value, err = store.Read(id, "music", "")
	if err != nil {
		t.Fatal(err)
	}
	music = value.(Object)
	if music["state"] != "offline" || music["translationEnabled"] != true || music["phoneticEnabled"] != true ||
		music["backgroundEnabled"] != true || music["lines"] != nil || music["title"] != nil {
		t.Fatalf("disconnect lost display flags or retained old song: %v", music)
	}
	if _, err := store.Exchange(id, Object{"music": Object{"state": "idle"}}); err != nil {
		t.Fatal(err)
	}
	value, err = store.Read(id, "music", "")
	if err != nil || value.(Object)["translationEnabled"] != false || value.(Object)["phoneticEnabled"] != false ||
		value.(Object)["backgroundEnabled"] != false || value.(Object)["lines"] != nil {
		t.Fatalf("legacy/disabled display flags were not reset: %v %v", value, err)
	}
}

func TestPairingStatusExchangePreservesConsoleUntilRefresh(t *testing.T) {
	store := newPairingStore(t)
	id, action := registerPairingDevice(t, store), newID()
	icon := "data:image/png;base64," + base64.StdEncoding.EncodeToString([]byte("\x89PNG\r\n\x1a\n"))
	console := []any{Object{"id": action, "name": "应用", "kind": "app", "state": "idle", "icon": icon}}
	if _, err := store.Exchange(id, Object{"status": Object{}, "console": console}); err != nil {
		t.Fatal(err)
	}
	store.mu.Lock()
	consoleAt := store.snapshots[id].consoleAt
	store.mu.Unlock()
	if _, err := store.Exchange(id, Object{"status": Object{}}); err != nil {
		t.Fatal(err)
	}
	current, err := store.Read(id, "console", "")
	if err != nil {
		t.Fatal(err)
	}
	items := current.([]any)
	if len(items) != 1 || items[0].(Object)["id"] != action || items[0].(Object)["icon"] != icon {
		t.Fatalf("status-only exchange lost console or icon: %v", current)
	}
	store.mu.Lock()
	unchanged := store.snapshots[id].consoleAt.Equal(consoleAt)
	// 省略未变快照只能减少上传，不能替旧控制台续期；过期后必须重新上传。
	store.snapshots[id].consoleAt = time.Now().Add(-freshTTL - time.Second)
	store.mu.Unlock()
	if !unchanged {
		t.Fatal("status-only exchange refreshed console timestamp")
	}
	if _, err := store.Exchange(id, Object{"status": Object{}}); err != nil {
		t.Fatal(err)
	}
	_, err = store.Read(id, "console", "")
	pairingError(t, err, 503)
	if _, err := store.Exchange(id, Object{"status": Object{}, "console": console}); err != nil {
		t.Fatal(err)
	}
	current, err = store.Read(id, "console", "")
	if err != nil || len(current.([]any)) != 1 || current.([]any)[0].(Object)["icon"] != icon {
		t.Fatalf("console refresh did not restore readable icon: %v %v", current, err)
	}
}

func TestPairingCleanConsoleBoundaries(t *testing.T) {
	raw := append([]byte("\x89PNG\r\n\x1a\n"), make([]byte, 40000-8)...)
	icon := "data:image/png;base64," + base64.StdEncoding.EncodeToString(raw)
	base := Object{"id": newID(), "name": "更新订阅", "kind": "subscription", "state": "idle", "icon": icon, "lastUpdatedAt": float64(1800000000)}
	result, err := cleanConsole([]any{base})
	if err != nil || result[0].(Object)["icon"] != icon {
		t.Fatalf("valid boundary rejected: %v", err)
	}
	for _, value := range []any{nil, true, "1800000000", float64(0), float64(-1), math.NaN(), math.Inf(1), float64(253402300800)} {
		item := clone(base)
		item["lastUpdatedAt"] = value
		if _, err := cleanConsole([]any{item}); err == nil {
			t.Fatalf("invalid update time accepted: %v", value)
		}
	}
	for _, value := range []string{icon + "AAAA", "data:image/png;base64," + base64.StdEncoding.EncodeToString(append(raw, 0)), "data:image/png;base64,AAAA", icon[:30] + "\n" + icon[30:]} {
		item := clone(base)
		item["icon"] = value
		if _, err := cleanConsole([]any{item}); err == nil {
			t.Fatal("invalid icon accepted")
		}
	}
	if _, err := cleanConsole([]any{base, base}); err == nil {
		t.Fatal("duplicate console identity accepted")
	}
	item := clone(base)
	item["kind"], item["lastUpdatedAt"] = "app", "must be dropped"
	result, err = cleanConsole([]any{item})
	if err != nil || result[0].(Object)["lastUpdatedAt"] != nil {
		t.Fatalf("non-subscription update field retained: %v %v", result, err)
	}
}

func TestPairingThrottleBoundary(t *testing.T) {
	store := newPairingStore(t)
	for i := 0; i < 2; i++ {
		if err := store.Throttle("peer", 2, time.Minute); err != nil {
			t.Fatal(err)
		}
	}
	pairingError(t, store.Throttle("peer", 2, time.Minute), 429)
	store.mu.Lock()
	element := store.buckets["peer"]
	bucket := element.Value.(throttleBucket)
	bucket.start = time.Now().Add(-time.Minute)
	element.Value = bucket
	store.mu.Unlock()
	if err := store.Throttle("peer", 2, time.Minute); err != nil {
		t.Fatalf("expired throttle did not reset: %v", err)
	}
	for i := 0; i < 4200; i++ {
		if err := store.Throttle(newID(), 1, time.Minute); err != nil {
			t.Fatal(err)
		}
	}
	if len(store.buckets) != 4096 || store.order.Len() != 4096 {
		t.Fatalf("throttle history is unbounded: %d", len(store.buckets))
	}
}
