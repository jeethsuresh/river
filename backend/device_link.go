package main

import (
	"crypto/subtle"
	"encoding/base64"
	"net/http"
	"net/url"
	"time"

	"github.com/jeethsuresh/river/backend/internal/gravitas"
)

// Only the new device holds the poll verifier. The separate QR secret stays
// on the two clients. The relay stores one opaque envelope per protocol step.
type deviceLink struct {
	expires                                 time.Time
	challenge, platform                     string
	account                                 gravitas.Identity
	scanner, receiver                       string
	authorization, session, matrixID        string
	hello, device, flow, payload, confirmed string
}

func (s *server) pruneDeviceLinks() {
	for id, link := range s.deviceLinks {
		if !link.expires.After(time.Now()) {
			delete(s.matrixLinks, link.matrixID)
			delete(s.deviceLinks, id)
		}
	}
}

func (l *deviceLink) matches(a gravitas.Authorization) bool {
	return l.account.Issuer == a.Issuer && l.account.Subject == a.Subject &&
		l.account.UserID == a.UserID && a.UserID != ""
}

// A browser can issue two independent app grants under one Gravitas login.
// Bind roles to the individual grant, including its unique session-check proof.
func qrBinding(a gravitas.Authorization) string {
	return challenge(a.SessionID + "|" + a.CheckToken)
}

const qrReturn = "/device/qr/"

// The signed-in scanner requested a separate browser grant for the same
// account. Never overwrite its cookie or hand its refresh token to a peer.
func (s *server) qrGrant(w http.ResponseWriter, r *http.Request, next string, a gravitas.Authorization, expires time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneDeviceLinks()
	var link *deviceLink
	for _, candidate := range s.deviceLinks {
		if candidate.authorization != "" && next == qrReturn+candidate.authorization {
			link = candidate
			break
		}
	}
	if link == nil || !link.matches(a) || qrBinding(a) == link.scanner {
		fail(w, 403, "invalid_device_grant")
		return
	}
	value, _, err := s.auth.EncodeAppSession(a, a.AccessToken, expires)
	if err != nil {
		fail(w, 400, "invalid_device_grant")
		return
	}
	s.pruneMatrixLinks()
	if len(s.matrixLinks) >= 256 {
		fail(w, 429, "too_many_requests")
		return
	}
	if s.matrixLinks == nil {
		s.matrixLinks = map[string]*matrixLink{}
	}
	link.authorization = ""
	link.session, link.receiver, link.matrixID = value, qrBinding(a), random()
	s.matrixLinks[link.matrixID] = &matrixLink{
		Challenge: link.challenge, Issuer: a.Issuer, Subject: a.Subject, UserID: a.UserID,
		SessionID: a.SessionID, Platform: "web_temporary", Expires: link.expires,
	}
	http.Redirect(w, r, "/matrix/link?id="+link.matrixID, http.StatusSeeOther)
}

func (s *server) deviceLinkStep(w http.ResponseWriter, r *http.Request, session *gravitas.AppSession) {
	var in struct {
		ID, Step, Platform, Challenge, Verifier, Envelope string
	}
	if r.Method != "POST" || !s.auth.ValidMutation(r) || decode(r, &in) != nil || len(in.Envelope) > 4096 {
		fail(w, 400, "invalid_request")
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pruneDeviceLinks()
	if in.Step == "new" {
		proof, err := base64.RawURLEncoding.DecodeString(in.Challenge)
		if err != nil || len(proof) != 32 || (session == nil && in.Platform != "native" && in.Platform != "web") {
			fail(w, 400, "invalid_request")
			return
		}
		if len(s.deviceLinks) >= 512 {
			fail(w, 429, "too_many_requests")
			return
		}
		if s.deviceLinks == nil {
			s.deviceLinks = map[string]*deviceLink{}
		}
		id := random()
		link := &deviceLink{expires: time.Now().Add(5 * time.Minute), challenge: in.Challenge, platform: in.Platform}
		if session != nil {
			link.platform, link.account, link.receiver = "verify", session.Authorization.Identity, qrBinding(session.Authorization)
		}
		s.deviceLinks[id] = link
		respond(w, 200, map[string]any{"id": id, "expires": link.expires.Unix()})
		return
	}
	link := s.deviceLinks[in.ID]
	if link == nil {
		fail(w, 403, "expired_device_link")
		return
	}
	if in.Step == "claim" && session != nil && link.scanner == "" && in.Envelope != "" && in.Platform == link.platform {
		a := session.Authorization
		if link.platform == "verify" && !link.matches(a) {
			fail(w, 403, "wrong_account")
			return
		}
		link.scanner, link.account, link.hello = qrBinding(a), a.Identity, in.Envelope
		result := map[string]any{"expires": link.expires.Unix()}
		if link.platform != "verify" {
			link.authorization = random()
			result["path"] = "/auth/gravitas/start?" + url.Values{"username": {a.UserID}, "next": {qrReturn + link.authorization}}.Encode()
		}
		respond(w, 200, result)
		return
	}
	scanner := session != nil && link.matches(session.Authorization) && qrBinding(session.Authorization) == link.scanner && in.Verifier == ""
	receiver := len(in.Verifier) == 43 && subtle.ConstantTimeCompare([]byte(link.challenge), []byte(challenge(in.Verifier))) == 1 &&
		((session == nil && link.platform != "verify" && (link.receiver == "" || link.session != "")) ||
			(session != nil && link.matches(session.Authorization) && link.receiver == qrBinding(session.Authorization)))
	out := map[string]any{}
	switch {
	case in.Step == "cancel" && (scanner || receiver):
		delete(s.matrixLinks, link.matrixID)
		delete(s.deviceLinks, in.ID)
	case in.Step == "poll" && receiver:
		out["hello"], out["flow"], out["payload"] = link.hello, link.flow, link.payload
		out["confirmed"] = link.confirmed
		if m := s.matrixLinks[link.matrixID]; m != nil && m.Completed {
			out["approved"] = m.Error == ""
			out["declined"] = m.Error != ""
		}
	case in.Step == "redeem" && receiver && session == nil && link.session != "":
		m := s.matrixLinks[link.matrixID]
		if m == nil || !m.Completed || m.Error != "" || m.Token == "" {
			fail(w, 403, "unapproved_device_link")
			return
		}
		if link.platform == "web" {
			if err := s.auth.SetSessionValue(w, link.session); err != nil {
				fail(w, 403, "expired_device_link")
				return
			}
		} else {
			out["session"] = link.session
		}
		link.session = ""
		out["id"], out["expires_at"] = link.matrixID, link.expires.Unix()
		out["user_id"], out["homeserver"] = link.account.UserID, link.account.Issuer
	case in.Step == "device" && receiver && session != nil && link.hello != "" && link.device == "" && in.Envelope != "":
		link.device = in.Envelope
	case in.Step == "wait" && scanner:
		out["device"] = link.device
	case in.Step == "flow" && scanner && link.device != "" && link.flow == "" && in.Envelope != "":
		link.flow = in.Envelope
	case in.Step == "payload" && scanner && link.flow != "" && link.payload == "" && in.Envelope != "":
		link.payload = in.Envelope
	case in.Step == "confirmed" && scanner && link.payload != "" && link.confirmed == "" && in.Envelope != "":
		link.confirmed = in.Envelope
	default:
		fail(w, 403, "invalid_device_link")
		return
	}
	respond(w, 200, out)
}
