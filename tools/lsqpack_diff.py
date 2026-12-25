#!/usr/bin/env python3
"""Randomized interoperability test with ls-qpack, in both directions.

Streams are delayed, split and reordered; sections block, streams carry several
sections and are cancelled; table capacities are small. Also compares the static
tables and, given a checkout of https://github.com/qpackers/qifs, the
compression achieved by both encoders.

usage: lsqpack_diff.py DRIVER RUNS [QIFS_DIRECTORY]
"""

import os
import random
import re
import subprocess
import sys
from collections import Counter, deque

import pylsqpack

NAMES = [b"x-a", b"x-bb", b":path", b"user-agent", b"cookie", b"content-length",
         b"x-long-name-here", b"authorization"]

# How much larger than that of ls-qpack our output may be.
COMPRESSION_TOLERANCE = 1.10


class Driver:
    def __init__(self, path):
        self.process = subprocess.Popen([path], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def call(self, *words):
        self.process.stdin.write((" ".join(map(str, words)) + "\n").encode())
        self.process.stdin.flush()
        line = self.process.stdout.readline().decode()
        if not line.startswith("OK"):
            raise RuntimeError("driver: " + (line.strip() or "died"))
        return line.split()[1:]


def dump(data):
    return data.hex() or "-"


def parse(word):
    return b"" if word == "-" else bytes.fromhex(word)


def dump_headers(headers):
    return ",".join(f"{name.hex()}:{value.hex()}" for name, value in headers) or "-"


def parse_headers(word):
    if word == "-":
        return []
    return [tuple(bytes.fromhex(part) for part in field.split(":")) for field in word.split(",")]


class OurEncoder:
    def __init__(self, driver, maximum, capacity, blocked):
        self.driver = driver
        self.initial = b""

    def encode(self, stream_id, headers):
        instructions, section = self.driver.call("ENCODE", stream_id, dump_headers(headers))
        return parse(instructions), parse(section)

    def feed(self, data):
        self.driver.call("DECODER_STREAM", dump(data))


class TheirEncoder:
    def __init__(self, driver, maximum, capacity, blocked):
        self.encoder = pylsqpack.Encoder()
        self.initial = self.encoder.apply_settings(maximum, blocked)

    def encode(self, stream_id, headers):
        return self.encoder.encode(stream_id, headers)

    def feed(self, data):
        self.encoder.feed_decoder(data)


class OurDecoder:
    def __init__(self, driver, maximum, blocked):
        self.driver = driver

    def feed(self, data):
        instructions, *sections = self.driver.call("ENCODER_STREAM", dump(data))
        pairs = (section.split("=") for section in sections)
        return parse(instructions), [(int(stream_id), parse_headers(headers)) for stream_id, headers in pairs]

    def decode(self, stream_id, section):
        reply = self.driver.call("DECODE", stream_id, dump(section))
        if reply == ["BLOCKED"]:
            return None
        return parse(reply[0]), parse_headers(reply[1])

    def cancel(self, stream_id):
        return parse(self.driver.call("CANCEL", stream_id)[0])


class TheirDecoder:
    def __init__(self, driver, maximum, blocked):
        self.decoder = pylsqpack.Decoder(maximum, blocked)

    def feed(self, data):
        instructions, sections = b"", []
        for stream_id in self.decoder.feed_encoder(data):
            control, headers = self.decoder.resume_header(stream_id)
            instructions += control
            sections.append((stream_id, headers))
        return instructions, sections

    def decode(self, stream_id, section):
        try:
            return self.decoder.feed_header(stream_id, section)
        except pylsqpack.StreamBlocked:
            return None

    def cancel(self, stream_id):
        return self.decoder.cancel_stream(stream_id)


def random_headers(rng):
    def value():
        return rng.choice([b"", b"1", b"abc", b"v%d" % rng.randrange(12), b"w" * rng.randrange(60),
                           bytes(rng.randrange(256) for _ in range(5))])
    return [(rng.choice(NAMES), value()) for _ in range(rng.randrange(1, 7))]


def run(driver, seed, encoder_class, decoder_class, stats):
    rng = random.Random(seed)
    maximum = rng.choice([0, 64, 128, 256, 512, 4096])
    capacity = rng.choice([maximum, rng.randrange(maximum + 1)])
    blocked = rng.choice([0, 1, 2, 5, 16])
    driver.call("NEW", maximum, capacity, blocked)
    encoder = encoder_class(driver, maximum, capacity, blocked)
    decoder = decoder_class(driver, maximum, blocked)

    encoder_stream, decoder_stream = bytearray(encoder.initial), bytearray()
    sent, waiting, cancelled = {}, {}, set()
    next_id = 0

    def received(headers, expected):
        stats["sections"] += 1
        if headers != expected:
            raise RuntimeError("headers differ")

    def deliver_encoder_stream(size):
        data = bytes(encoder_stream[:size])
        del encoder_stream[:size]
        instructions, sections = decoder.feed(data)
        decoder_stream.extend(instructions)
        for stream_id, headers in sections:
            stats["unblocked"] += 1
            received(headers, waiting.pop(stream_id))

    def deliver_section(stream_id):
        section, expected = sent[stream_id].popleft()
        stats["dynamic"] += section[0] != 0
        result = decoder.decode(stream_id, section)
        if result is None:
            stats["blocked"] += 1
            waiting[stream_id] = expected
        else:
            decoder_stream.extend(result[0])
            received(result[1], expected)

    def deliverable():
        return [stream_id for stream_id, sections in sent.items()
                if sections and stream_id not in waiting and stream_id not in cancelled]

    for _ in range(200):
        action = rng.randrange(100)
        if action < 32:
            if next_id and rng.randrange(3) == 0:
                stream_id = rng.randrange(next_id // 4) * 4
                if stream_id in cancelled:
                    continue
            else:
                stream_id, next_id = next_id, next_id + 4
            headers = random_headers(rng)
            instructions, section = encoder.encode(stream_id, headers)
            encoder_stream.extend(instructions)
            sent.setdefault(stream_id, deque()).append((section, headers))
        elif action < 57 and encoder_stream:
            deliver_encoder_stream(rng.randrange(1, 60))
        elif action < 82:
            if candidates := deliverable():
                deliver_section(rng.choice(candidates))
        elif action < 96 and decoder_stream:
            size = rng.randrange(1, 6)
            data = bytes(decoder_stream[:size])
            del decoder_stream[:size]
            encoder.feed(data)
        elif action < 99:
            candidates = [stream_id for stream_id in sent if stream_id not in cancelled]
            if candidates:
                stream_id = rng.choice(candidates)
                cancelled.add(stream_id)
                waiting.pop(stream_id, None)
                decoder_stream.extend(decoder.cancel(stream_id))
                stats["cancelled"] += 1

    # Everything has to arrive in the end.
    deliver_encoder_stream(len(encoder_stream))
    while candidates := deliverable():
        deliver_section(candidates[0])
    if waiting:
        raise RuntimeError("sections remain blocked")
    encoder.feed(bytes(decoder_stream))


def compare_static_tables(driver):
    driver.call("NEW", 0, 0, 0)
    ours, theirs = OurDecoder(driver, 0, 0), TheirDecoder(driver, 0, 0)
    for index in range(99):
        section = b"\0\0" + (bytes([0xC0 | index]) if index < 63 else bytes([0xFF, index - 63]))
        if ours.decode(0, section) != theirs.decode(0, section):
            raise RuntimeError(f"static table entry {index} differs")
    print("static tables are equal")


def read_qif(path):
    sections, section = [], []
    with open(path, "rb") as file:
        for line in file.read().split(b"\n"):
            if line.startswith(b"#"):
                continue
            if line:
                section.append(tuple(line.split(b"\t", 1)))
            elif section:
                sections.append(section)
                section = []
    return sections + ([section] if section else [])


def compressed_size(encoder, decoder, sections, delay):
    """Size of all sections and instructions. Acknowledgments arrive after
    `delay` further sections."""
    total, acknowledgments = len(encoder.initial), deque()
    decoder.feed(encoder.initial)
    for index, headers in enumerate(sections):
        instructions, section = encoder.encode(index * 4, headers)
        total += len(instructions) + len(section)
        control = decoder.feed(instructions)[0]
        more, decoded = decoder.decode(index * 4, section)
        if decoded != headers:
            raise RuntimeError("headers differ")
        acknowledgments.append(control + more)
        if len(acknowledgments) > delay:
            encoder.feed(acknowledgments.popleft())
    return total


def compare_compression(driver, directory):
    good = True
    print(f"{'corpus':<12}{'capacity':>9}{'delay':>6}{'blocked':>8}{'original':>10}{'ls-qpack':>10}{'ours':>8}")
    for corpus in ("fb-req-hq", "fb-resp-hq", "netbsd"):
        sections = read_qif(os.path.join(directory, "qifs", corpus + ".qif"))
        original = sum(len(name) + len(value) for section in sections for name, value in section)
        for capacity, delay, blocked in ((256, 0, 100), (512, 0, 100), (4096, 0, 100), (4096, 3, 100),
                                         (4096, 10, 100), (4096, 3, 0), (16384, 3, 100)):
            driver.call("NEW", capacity, capacity, blocked)
            args = (driver, capacity, capacity, blocked)
            # pylsqpack never sends Insert Count Increments, without which an
            # encoder that must not block cannot use the dynamic table at all.
            theirs = compressed_size(TheirEncoder(*args), OurDecoder(driver, capacity, blocked), sections, delay)
            driver.call("NEW", capacity, capacity, blocked)
            ours = compressed_size(OurEncoder(*args), OurDecoder(driver, capacity, blocked), sections, delay)
            verdict = "" if ours <= theirs * COMPRESSION_TOLERANCE else "  TOO LARGE"
            good = good and not verdict
            print(f"{corpus:<12}{capacity:>9}{delay:>6}{blocked:>8}{original:>10}{theirs:>10}{ours:>8}{verdict}")
    return good


def main():
    if len(sys.argv) not in (3, 4) or int(sys.argv[2]) <= 0:
        sys.exit(__doc__)
    driver, runs = Driver(sys.argv[1]), int(sys.argv[2])
    good = True
    compare_static_tables(driver)

    for title, encoder_class, decoder_class in (("ours -> ls-qpack", OurEncoder, TheirDecoder),
                                                ("ls-qpack -> ours", TheirEncoder, OurDecoder)):
        stats, failures, first = Counter(), Counter(), {}
        for seed in range(runs):
            try:
                run(driver, seed, encoder_class, decoder_class, stats)
            except (RuntimeError, ValueError, pylsqpack.DecompressionFailed,
                    pylsqpack.EncoderStreamError, pylsqpack.DecoderStreamError) as error:
                message = re.sub(r"\d+", "N", f"{type(error).__name__}: {error}")
                failures[message] += 1
                first.setdefault(message, seed)
        print(f"{title}: {runs} runs, {dict(stats)}, {failures.total()} failures")
        for message, count in failures.items():
            print(f"  {count}x {message} (first with seed {first[message]})")
        for event in ("sections", "dynamic", "blocked", "unblocked", "cancelled"):
            if not stats[event]:
                print(f"  never covered: {event}")
                good = False
        good = good and not failures

    if len(sys.argv) == 4:
        good = compare_compression(driver, sys.argv[3]) and good
    sys.exit(0 if good else 1)


if __name__ == "__main__":
    main()
