// Package proto defines the tiny UDP wire format shared by pmd-app and
// trafficgen. One datagram stands in for one GTP-U packet of a PDU session.
package proto

import (
	"encoding/binary"
	"errors"
)

const (
	Magic uint32 = 0x504d4431 // "PMD1"
	Size         = 32

	TypeData   uint8 = 1
	TypeFin    uint8 = 2
	FlagAck    uint8 = 0x80
	FlagReject uint8 = 0x40
)

var ErrShort = errors.New("short or foreign packet")

type Packet struct {
	Type    uint8
	Session uint64
	Seq     uint64
	SentNs  int64
}

func (p *Packet) Marshal(b []byte) []byte {
	b = b[:Size]
	binary.BigEndian.PutUint32(b[0:4], Magic)
	b[4] = p.Type
	b[5], b[6], b[7] = 0, 0, 0
	binary.BigEndian.PutUint64(b[8:16], p.Session)
	binary.BigEndian.PutUint64(b[16:24], p.Seq)
	binary.BigEndian.PutUint64(b[24:32], uint64(p.SentNs))
	return b
}

func (p *Packet) Unmarshal(b []byte) error {
	if len(b) < Size || binary.BigEndian.Uint32(b[0:4]) != Magic {
		return ErrShort
	}
	p.Type = b[4]
	p.Session = binary.BigEndian.Uint64(b[8:16])
	p.Seq = binary.BigEndian.Uint64(b[16:24])
	p.SentNs = int64(binary.BigEndian.Uint64(b[24:32]))
	return nil
}
