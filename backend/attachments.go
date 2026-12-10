package main

import (
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
)

var mediaID = regexp.MustCompile(`^[A-Za-z0-9_-]{1,255}$`)

const maxAttachmentBytes = 32 << 20

// Public River entries can carry the keys to Matrix media encrypted by the
// uploader. Anonymous readers only need access to the same bytes the local
// homeserver already makes available to unauthenticated Matrix clients.
func (s *server) publicAttachment(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		fail(w, http.StatusMethodNotAllowed, "Method not allowed")
		return
	}
	issuer, _ := url.Parse(s.auth.Issuer)
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/public/attachment/"), "/")
	if len(parts) != 2 || parts[0] != issuer.Host || !mediaID.MatchString(parts[1]) {
		fail(w, http.StatusNotFound, "Attachment unavailable")
		return
	}
	upstream := issuer.JoinPath("_matrix", "media", "v3", "download", parts[0], parts[1])
	upstream.RawQuery = "allow_remote=false"
	req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, upstream.String(), nil)
	if err != nil {
		fail(w, http.StatusBadGateway, "Attachment unavailable")
		return
	}
	res, err := s.auth.HTTP.Do(req)
	if err != nil {
		fail(w, http.StatusBadGateway, "Attachment unavailable")
		return
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK || res.ContentLength > maxAttachmentBytes {
		fail(w, http.StatusNotFound, "Attachment unavailable")
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Disposition", "attachment")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; sandbox")
	if res.ContentLength >= 0 {
		w.Header().Set("Content-Length", res.Header.Get("Content-Length"))
	}
	_, _ = io.Copy(w, io.LimitReader(res.Body, maxAttachmentBytes))
}
