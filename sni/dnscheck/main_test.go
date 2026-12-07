package main

import (
	"context"
	"errors"
	"testing"

	"github.com/libdns/libdns"
)

type fakeDNS struct {
	records           []libdns.Record
	addErr, deleteErr error
	duplicate         bool
	removed           []libdns.Record
}

func (f *fakeDNS) GetRecords(context.Context, string) ([]libdns.Record, error) {
	return append([]libdns.Record(nil), f.records...), nil
}

func (f *fakeDNS) AppendRecords(_ context.Context, _ string, records []libdns.Record) ([]libdns.Record, error) {
	f.records = append(f.records, records...)
	if f.duplicate {
		f.records = append(f.records, records...)
	}
	return records, f.addErr
}

func (f *fakeDNS) DeleteRecords(_ context.Context, _ string, records []libdns.Record) ([]libdns.Record, error) {
	if f.deleteErr != nil {
		return nil, f.deleteErr
	}
	f.removed = append(f.removed, records...)
	for _, record := range records {
		for i, existing := range f.records {
			if existing.RR() == record.RR() {
				f.records = append(f.records[:i], f.records[i+1:]...)
				break
			}
		}
	}
	return records, nil
}

func TestDNSProbe(t *testing.T) {
	probe := libdns.TXT{Name: "_rns-check-fixture", Text: "fixture"}
	other := libdns.TXT{Name: probe.Name, Text: "someone-elses-record"}
	for _, test := range []struct {
		name                  string
		addErr, deleteErr     error
		duplicate             bool
		wantError, wantDelete bool
	}{
		{name: "cleans only its own record", wantDelete: true},
		{name: "timeout after creation", addErr: errors.New("POST timeout"), wantError: true, wantDelete: true},
		{name: "cleanup denied", deleteErr: errors.New("403"), wantError: true},
		{name: "ambiguous match", duplicate: true, wantError: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			fake := &fakeDNS{records: []libdns.Record{other}, addErr: test.addErr, deleteErr: test.deleteErr, duplicate: test.duplicate}
			err := checkRecord(context.Background(), fake, "example.test.", probe)
			if (err != nil) != test.wantError || (len(fake.removed) != 0) != test.wantDelete {
				t.Fatalf("error=%v, removed=%v", err, fake.removed)
			}
			if len(fake.records) == 0 || fake.records[0].RR() != other.RR() {
				t.Fatal("foreign TXT was altered")
			}
			if test.wantDelete && len(fake.records) != 1 {
				t.Fatal("probe was not cleaned up")
			}
		})
	}
}
