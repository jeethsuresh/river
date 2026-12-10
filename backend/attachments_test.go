package main

import (
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/jeethsuresh/river/backend/internal/gravitas"
)

func TestPublicAttachmentUsesOnlyLocalMatrixMedia(t *testing.T) {
	for _, tc := range []struct {
		name, method, target string
		upstream, expected   int
		size                 int64
	}{
		{"local media", "GET", "gravitas.cool/item", 200, 200, 5},
		{"upstream denies anonymous access", "GET", "gravitas.cool/item", 401, 404, 5},
		{"upstream redirect", "GET", "gravitas.cool/item", 302, 404, 5},
		{"oversize", "GET", "gravitas.cool/item", 200, 404, maxAttachmentBytes + 1},
		{"remote", "GET", "example.org/item", 0, 404, 0},
		{"extra path", "GET", "gravitas.cool/item/extra", 0, 404, 0},
		{"write", "POST", "gravitas.cool/item", 0, 405, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			s := &server{auth: &gravitas.Client{
				Issuer: "https://gravitas.cool",
				HTTP: &http.Client{
					Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
						calls++
						if req.URL.String() != "https://gravitas.cool/_matrix/media/v3/download/gravitas.cool/item?allow_remote=false" ||
							req.Header.Get("Authorization") != "" || req.Header.Get("Cookie") != "" {
							t.Errorf("unexpected upstream request %s", req.URL)
						}
						return &http.Response{
							StatusCode: tc.upstream, ContentLength: tc.size,
							Header: http.Header{"Content-Type": {"text/html"}, "Content-Length": {"5"}},
							Body:   io.NopCloser(strings.NewReader("bytes")),
						}, nil
					}),
					CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
				},
			}}
			result := request(s, tc.method, "/api/public/attachment/"+tc.target, "", "dont-forward")
			if result.Code != tc.expected || (calls != 0) != (tc.upstream != 0) {
				t.Fatalf("status %d, upstream calls %d", result.Code, calls)
			}
			if tc.expected == 200 && (result.Body.String() != "bytes" ||
				result.Header().Get("Content-Type") != "application/octet-stream" ||
				result.Header().Get("Content-Disposition") != "attachment") {
				t.Fatal("attachment must be served as inert bytes")
			}
		})
	}
}
