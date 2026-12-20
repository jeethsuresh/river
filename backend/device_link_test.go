package main

import (
	"encoding/json"
	"github.com/jeethsuresh/river/backend/internal/gravitas"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

func qrStep(t *testing.T, s *server, token, id, step, platform, proof, envelope string, want int) map[string]any {
	t.Helper()
	data := map[string]string{"id": id, "step": step, "platform": platform, "envelope": envelope}
	if step == "new" {
		data["challenge"] = challenge(proof)
	} else {
		data["verifier"] = proof
	}
	body, _ := json.Marshal(data)
	path := "/api/qr"
	if token == "" {
		path = "/api/native/qr"
	}
	w := request(s, "POST", path, string(body), token)
	if w.Code != want {
		t.Fatalf("%s: got %d, expected %d", step, w.Code, want)
	}
	var result map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil {
		t.Fatal(err)
	}
	return result
}

func TestExistingDeviceLink(t *testing.T) {
	s, token, _, proof, revoked := matrixFixture(t, "native")
	id := qrStep(t, s, token, "", "new", "verify", proof, "", 200)["id"].(string)
	qrStep(t, s, "", id, "poll", "verify", proof, "", 403)
	qrStep(t, s, token, id, "claim", "web", "", "hello", 403)
	other := matrixIdentity(s)
	other.Authorization.Subject = "bob"
	w := httptest.NewRecorder()
	r := httptest.NewRequest("POST", "/api/qr", strings.NewReader(`{"id":"`+id+`","step":"claim","platform":"verify","envelope":"hello"}`))
	r.Header.Set("X-Gravitas-CSRF", "1")
	s.deviceLinkStep(w, r, &other)
	if w.Code != 403 {
		t.Fatal("cross-account claim")
	}
	result := qrStep(t, s, token, id, "claim", "verify", "", "hello", 200)
	if result["path"] != nil {
		t.Fatal("existing device started login")
	}
	qrStep(t, s, token, id, "claim", "verify", "", "again", 403)
	qrStep(t, s, token, id, "device", "verify", random(), "device", 403)
	qrStep(t, s, token, id, "device", "verify", proof, "device", 200)
	qrStep(t, s, token, id, "payload", "verify", "", "code", 403)
	qrStep(t, s, token, id, "flow", "verify", "", "flow", 200)
	qrStep(t, s, token, id, "confirmed", "verify", "", "premature", 403)
	qrStep(t, s, token, id, "payload", "verify", "", "code", 200)
	qrStep(t, s, token, id, "confirmed", "verify", proof, "wrong-role", 403)
	qrStep(t, s, token, id, "confirmed", "verify", "", "accepted", 200)
	qrStep(t, s, token, id, "confirmed", "verify", "", "replay", 403)
	qrStep(t, s, token, id, "payload", "verify", "", "another", 403)
	*revoked = true
	qrStep(t, s, token, id, "poll", "verify", proof, "", 401)
	*revoked = false
	result = qrStep(t, s, token, id, "poll", "verify", proof, "", 200)
	if result["confirmed"] != "accepted" || result["payload"] != "code" || result["flow"] != "flow" || result["hello"] != "hello" {
		t.Fatal("incorrect envelopes")
	}
	qrStep(t, s, token, id, "cancel", "verify", proof, "", 200)
	qrStep(t, s, token, id, "poll", "verify", proof, "", 403)
}

func TestQRSignInFreshGrantAndOneTimeRedemption(t *testing.T) {
	for _, platform := range []string{"web", "native"} {
		t.Run(platform, func(t *testing.T) {
			s, token, _, proof, _ := matrixFixture(t, "native")
			id := qrStep(t, s, "", "", "new", platform, proof, "", 200)["id"].(string)
			result := qrStep(t, s, token, id, "claim", platform, "", "hello", 200)
			path, err := url.Parse(result["path"].(string))
			if err != nil || path.Path != "/auth/gravitas/start" {
				t.Fatal("invalid grant URL")
			}
			next := path.Query().Get("next")
			grant := func(a gravitas.Authorization) *httptest.ResponseRecorder {
				w := httptest.NewRecorder()
				s.qrGrant(w, httptest.NewRequest("GET", "/auth/gravitas/callback", nil), next, a, time.Now().Add(time.Hour))
				return w
			}
			a := matrixIdentity(s).Authorization
			if grant(a).Code != 403 {
				t.Fatal("scanner session reused")
			}
			// An existing browser login can issue a fresh pair of app tokens.
			a.CheckToken = random()
			a.AccessToken = "new-grant"
			wrong := a
			wrong.Issuer = "https://other.example"
			if grant(wrong).Code != 403 {
				t.Fatal("issuer mismatch")
			}
			w := grant(a)
			if w.Code != 303 || len(w.Result().Cookies()) != 0 || grant(a).Code != 403 {
				t.Fatal("scanner cookie overwritten or browser grant replayed")
			}
			qrStep(t, s, "", id, "redeem", platform, proof, "", 403)
			request(s, "GET", w.Header().Get("Location"), "", "")
			mid := s.deviceLinks[id].matrixID
			request(s, "GET", "/matrix/callback?id="+mid+"&loginToken=short-lived", "", "")
			qrStep(t, s, "", id, "redeem", platform, random(), "", 403)
			status := qrStep(t, s, "", id, "poll", platform, proof, "", 200)
			if status["approved"] != true || status["session"] != nil || status["login_token"] != nil {
				t.Fatal("poll leaked credentials or failed")
			}
			w = request(s, "POST", "/api/native/qr", `{"step":"redeem","id":"`+id+`","verifier":"`+proof+`"}`, "")
			if w.Code != 200 || strings.Contains(w.Body.String(), "short-lived") {
				t.Fatal("invalid QR redemption")
			}
			var data map[string]any
			if err := json.Unmarshal(w.Body.Bytes(), &data); err != nil {
				t.Fatal(err)
			}
			var value string
			if platform == "web" {
				cookies := w.Result().Cookies()
				if len(cookies) != 1 || !cookies[0].HttpOnly || !cookies[0].Secure || data["session"] != nil {
					t.Fatal("web credentials must be cookie-only")
				}
				value = cookies[0].Value
			} else {
				value = data["session"].(string)
			}
			session, err := s.auth.DecodeAppSession(value)
			if err != nil || session.Authorization.SessionID != a.SessionID || session.LocalToken != "new-grant" || data["id"] != mid {
				t.Fatal("wrong grant")
			}
			qrStep(t, s, "", id, "redeem", platform, proof, "", 403)
			qrStep(t, s, token, id, "device", platform, proof, "peer", 403)
			qrStep(t, s, value, id, "device", platform, proof, "peer", 200)
			if qrStep(t, s, token, id, "wait", platform, "", "", 200)["device"] != "peer" {
				t.Fatal("fresh device never reached scanner")
			}
			s.deviceLinks[id].expires = time.Now().Add(-time.Second)
			qrStep(t, s, token, id, "wait", platform, "", "", 403)
			if s.matrixLinks[mid] != nil {
				t.Fatal("expired login token retained")
			}
		})
	}
}
