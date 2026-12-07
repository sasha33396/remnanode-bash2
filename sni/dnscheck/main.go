// dnscheck exercises the same libdns providers used by the Caddy modules.
package main

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/libdns/cloudflare"
	"github.com/libdns/libdns"
	"github.com/libdns/timeweb"
)

type provider interface {
	libdns.RecordGetter
	libdns.RecordAppender
	libdns.RecordDeleter
}

func main() {
	if len(os.Args) != 3 {
		fail("usage: dnscheck provider zone")
	}

	var dns provider
	switch os.Args[1] {
	case "cloudflare":
		token := os.Getenv("CF_API_TOKEN")
		if token == "" {
			fail("CF_API_TOKEN is missing from the container environment")
		}
		dns = &cloudflare.Provider{APIToken: token}
	case "timeweb":
		token := os.Getenv("TIMEWEB_API_TOKEN")
		if token == "" {
			fail("TIMEWEB_API_TOKEN is missing from the container environment")
		}
		dns = &timeweb.Provider{ApiToken: token, ApiURL: "https://api.timeweb.cloud/"}
	default:
		fail("unsupported DNS provider")
	}
	zone := os.Args[2] + "."
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	nonce := strings.ToLower(rand.Text())
	record := libdns.TXT{Name: "_rns-check-" + nonce, TTL: 600 * time.Second, Text: nonce}
	probe := record.Name + "." + zone
	fmt.Println("Проверочная TXT-запись:", probe)
	if err := checkRecord(ctx, dns, zone, record); err != nil {
		fail(err.Error() + ". Check test record: " + probe)
	}
	fmt.Println("Права чтения, создания и удаления TXT в DNS-зоне подтверждены.")
}

func checkRecord(ctx context.Context, dns provider, zone string, record libdns.TXT) error {
	before, err := dns.GetRecords(ctx, zone)
	if err != nil {
		return errors.New("DNS zone read failed")
	}
	if len(matchingRecords(before, record)) != 0 {
		return errors.New("DNS probe name and value already exist")
	}
	created, createErr := dns.AppendRecords(ctx, zone, []libdns.Record{record})
	cleanup, stop := context.WithTimeout(context.Background(), 25*time.Second)
	defer stop()
	visible, err := dns.GetRecords(cleanup, zone)
	if err != nil {
		return errors.New("DNS TXT read-back failed")
	}
	matches := matchingRecords(visible, record)
	if len(matches) != 1 {
		return errors.New("DNS probe record missing or ambiguous; no record deleted")
	}
	// Delete the exact record returned by the zone read, which carries its
	// provider ID. Never delete an unverified response from AppendRecords.
	deleted, deleteErr := dns.DeleteRecords(cleanup, zone, matches)
	after, readErr := dns.GetRecords(cleanup, zone)
	if deleteErr != nil || len(deleted) != 1 || readErr != nil || len(matchingRecords(after, record)) != 0 {
		return errors.New("DNS TXT cleanup not confirmed")
	}
	if createErr != nil || len(created) != 1 || len(matchingRecords(created, record)) != 1 {
		return errors.New("DNS TXT cleaned up but the create response was not confirmed")
	}
	return nil
}

func matchingRecords(records []libdns.Record, record libdns.TXT) []libdns.Record {
	var matches []libdns.Record
	target := record.RR()
	for _, current := range records {
		rr := current.RR()
		if strings.EqualFold(rr.Name, target.Name) && rr.Type == target.Type && rr.Data == target.Data {
			matches = append(matches, current)
		}
	}
	return matches
}

func fail(message string) {
	fmt.Fprintln(os.Stderr, message)
	os.Exit(1)
}
