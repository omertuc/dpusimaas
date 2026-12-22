#!/usr/bin/env python3
"""Connect one simulated guest's QEMU TCP socket NIC to one DPU veth.

Run on the disposable DPU guest as root. The listener is bounded to an
explicit management IPv4 address and one allowed peer (the Arm hypervisor).
The TCP link transports only complete Ethernet frames; it isn't a workload
route, IP proxy, or bridge between the two test endpoints.
"""
import argparse
import ipaddress
import selectors
import socket
import struct
import time

HEADER = struct.Struct('!I')
MAX_FRAME = 9216
PACKET_OUTGOING = 4
SOL_PACKET = 263
PACKET_ADD_MEMBERSHIP = 1
PACKET_MR_PROMISC = 1


def relay(conn, iface, seconds):
    deadline = time.monotonic() + seconds
    data = bytearray()
    to_host = to_dpu = 0
    with socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3)) as wire:
        wire.bind((iface, 0))
        # Return frames are addressed to the emulated host NIC, whose MAC is
        # not the MAC of the Linux veth. Request promiscuous membership only
        # while this socket is open; continue discarding outgoing echoes.
        membership = struct.pack('=IHH8s', socket.if_nametoindex(iface), PACKET_MR_PROMISC, 0, b'')
        wire.setsockopt(SOL_PACKET, PACKET_ADD_MEMBERSHIP, membership)
        with selectors.DefaultSelector() as ready:
            ready.register(conn, selectors.EVENT_READ)
            ready.register(wire, selectors.EVENT_READ)
            while (remaining := deadline - time.monotonic()) > 0:
                for key, _ in ready.select(remaining):
                    if key.fileobj is wire:
                        frame, address = wire.recvfrom(MAX_FRAME + 1)
                        if address[2] != PACKET_OUTGOING and 14 <= len(frame) <= MAX_FRAME:
                            conn.sendall(HEADER.pack(len(frame)) + frame)
                            to_host += 1
                    else:
                        block = conn.recv(16384)
                        if not block:
                            if data:
                                raise ValueError('incomplete Ethernet frame at disconnect')
                            print(f'Ethernet wire: {to_dpu} frames to DPU, {to_host} frames to host', flush=True)
                            return
                        data += block
                        while len(data) >= HEADER.size:
                            size = HEADER.unpack_from(data)[0]
                            if not 14 <= size <= MAX_FRAME:
                                raise ValueError(f'invalid Ethernet frame length: {size}')
                            end = HEADER.size + size
                            if len(data) < end:
                                break
                            wire.send(data[HEADER.size:end])
                            to_dpu += 1
                            del data[:end]
            raise TimeoutError('Ethernet probe reached its time limit')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bind', required=True, type=ipaddress.IPv4Address)
    parser.add_argument('--peer', required=True, type=ipaddress.IPv4Address)
    parser.add_argument('--port', default=16660, type=int)
    parser.add_argument('--seconds', default=300, type=int)
    args = parser.parse_args()
    if args.bind.is_unspecified or args.peer.is_unspecified or not (1 <= args.seconds <= 600):
        parser.error('explicit endpoint addresses and a bounded lifetime are required')
    with socket.socket() as server:
        server.settimeout(40)
        server.bind((str(args.bind), args.port))
        server.listen(1)
        started = time.monotonic()
        while True:
            server.settimeout(max(1, 40 - (time.monotonic() - started)))
            conn, address = server.accept()
            with conn:
                if address[0] != str(args.peer):
                    if time.monotonic() - started >= 40:
                        raise TimeoutError('expected hypervisor did not connect')
                    continue
                conn.settimeout(5)
                relay(conn, 'pf0hpf-w', args.seconds)
                break


if __name__ == '__main__':
    main()
