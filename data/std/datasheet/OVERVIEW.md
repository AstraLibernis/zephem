# Zig 0.17.1 at a glance

The standard library as Zig arranges it: each module, what it says it is for, and how much
it holds. Every command is listed in the module files ([README.md](README.md)).

| module | what it is for (Zig's own words) | functions | types | constants | fields & values | other names |
|---|---|---|---|---|---|---|
| `std` (its own members) |  | 1 | 0 | 110 | 0 | 23 |
| `std.BitStack` | Effectively a stack of u1 values implemented using ArrayList(u8). | 9 | 1 | 0 | 2 | 0 |
| `std.Build` |  | 534 | 343 | 341 | 1899 | 37 |
| `std.BufMap` | BufMap copies keys and values before they go into the map and frees them when they get removed. | 9 | 1 | 0 | 1 | 0 |
| `std.BufSet` | A BufSet is a set of strings. | 10 | 1 | 4 | 1 | 1 |
| `std.Deque` | A contiguous, growable, double-ended queue. | 32 | 2 | 1 | 5 | 0 |
| `std.DoublyLinkedList` | A doubly-linked list has a pair of pointers to both the head and tail of the list. | 9 | 2 | 0 | 4 | 1 |
| `std.DynLib` | Cross-platform dynamic library loading and symbol lookup. | 4 | 1 | 1 | 1 | 0 |
| `std.Io` | A cross-platform interface that abstracts all I/O operations and concurrency. | 740 | 186 | 386 | 755 | 51 |
| `std.MultiArrayList` | A MultiArrayList stores a list of a struct or tagged union type. | 44 | 2 | 3 | 6 | 0 |
| `std.PriorityQueue` | Priority queue for storing generic data. | 21 | 2 | 1 | 5 | 0 |
| `std.PriorityDequeue` | Priority Dequeue for storing generic data. | 20 | 2 | 1 | 5 | 0 |
| `std.Progress` | This API is non-allocating, non-fallible, thread-safe, and lock-free. | 17 | 11 | 9 | 49 | 0 |
| `std.Random` | The engines provided here should be initialized from an external source. | 70 | 15 | 21 | 33 | 3 |
| `std.SemanticVersion` | A software version formatted according to the Semantic Versioning 2.0.0 specification. | 5 | 2 | 0 | 7 | 0 |
| `std.SinglyLinkedList` | A singly-linked list is headed by a single forward pointer. | 9 | 2 | 0 | 2 | 0 |
| `std.Target` | All the details about the machine that will be executing code. | 144 | 116 | 1411 | 2401 | 19 |
| `std.Thread` | This struct represents a kernel thread. | 10 | 2 | 19 | 3 | 5 |
| `std.Treap` |  | 10 | 4 | 0 | 13 | 0 |
| `std.Uri` | Uniform Resource Identifier (URI) parsing roughly adhering to <https://tools.ietf.org/html/rfc3986>. | 21 | 4 | 6 | 19 | 0 |
| `std.array_list` |  | 126 | 3 | 7 | 7 | 2 |
| `std.array_hash_map` |  | 113 | 9 | 5 | 18 | 3 |
| `std.atomic` |  | 23 | 3 | 1 | 3 | 0 |
| `std.base64` | Base64 encoding/decoding as specified by [RFC 4648](https://datatracker.ietf.org/doc/html/rfc4648). | 11 | 5 | 7 | 12 | 0 |
| `std.bit_set` | This file defines several variants of bit sets. | 108 | 9 | 70 | 14 | 11 |
| `std.lang` | Types and values provided by the Zig language. | 9 | 120 | 280 | 3410 | 10 |
| `std.c` |  | 468 | 506 | 4484 | 3063 | 1265 |
| `std.coff` |  | 48 | 64 | 15 | 614 | 0 |
| `std.compress` | Compression algorithms. | 82 | 62 | 70 | 213 | 4 |
| `std.static_string_map` |  | 15 | 3 | 0 | 7 | 0 |
| `std.crypto` | Cryptography. | 595 | 211 | 1802 | 624 | 83 |
| `std.debug` |  | 256 | 70 | 179 | 288 | 30 |
| `std.dwarf` | DWARF debugging data format. | 0 | 22 | 739 | 52 | 0 |
| `std.elf` | Executable and Linkable Format. | 43 | 108 | 708 | 1337 | 61 |
| `std.enums` | This module contains utilities and data structures for working with enums. | 94 | 14 | 11 | 14 | 14 |
| `std.fmt` | String formatting and parsing. | 38 | 18 | 6 | 42 | 2 |
| `std.fs` | File System. | 51 | 9 | 24 | 25 | 19 |
| `std.spirv` |  | 8 | 3 | 16 | 24 | 0 |
| `std.hash` |  | 36 | 13 | 757 | 8 | 18 |
| `std.hash_map` |  | 64 | 6 | 4 | 5 | 9 |
| `std.heap` |  | 47 | 17 | 22 | 54 | 7 |
| `std.http` |  | 96 | 53 | 21 | 302 | 2 |
| `std.json` | JSON parsing and stringification conforming to RFC 8259. | 74 | 14 | 228 | 88 | 12 |
| `std.leb` |  | 3 | 1 | 0 | 0 | 0 |
| `std.log` | std.log is a standardized interface for logging which allows for the logging of programs and libraries using this interface to be formatted and filtered by the implementer of the `std.options.logFn` f… | 10 | 4 | 9 | 6 | 5 |
| `std.macho` |  | 20 | 56 | 265 | 459 | 3 |
| `std.math` |  | 312 | 17 | 24 | 36 | 20 |
| `std.mem` |  | 193 | 11 | 5 | 33 | 21 |
| `std.meta` |  | 40 | 2 | 7 | 1 | 0 |
| `std.os` |  | 1058 | 1165 | 5235 | 22500 | 318 |
| `std.pdb` | Program Data Base debugging information format. | 0 | 35 | 3 | 431 | 1 |
| `std.pie` |  | 1 | 1 | 0 | 0 | 0 |
| `std.posix` | POSIX API layer. | 54 | 12 | 1041 | 27 | 165 |
| `std.process` |  | 102 | 38 | 56 | 123 | 13 |
| `std.sort` |  | 19 | 2 | 0 | 2 | 0 |
| `std.simd` | SIMD (Single Instruction; Multiple Data) convenience functions. | 24 | 1 | 0 | 0 | 0 |
| `std.ascii` | The 7-bit [ASCII](https://en.wikipedia.org/wiki/ASCII) character encoding standard. | 30 | 3 | 39 | 2 | 2 |
| `std.tar` | Tar archive is single ordinary file which can contain many files (or directories, symlinks, ...). | 22 | 14 | 7 | 68 | 2 |
| `std.testing` |  | 56 | 10 | 24 | 28 | 1 |
| `std.time` |  | 11 | 8 | 34 | 19 | 14 |
| `std.tz` | The Time Zone Information Format (TZif) https://datatracker.ietf.org/doc/html/rfc8536 | 6 | 5 | 0 | 12 | 0 |
| `std.unicode` |  | 70 | 7 | 4 | 10 | 1 |
| `std.valgrind` |  | 55 | 9 | 2 | 54 | 0 |
| `std.wasm` |  | 1 | 15 | 6 | 577 | 0 |
| `std.zig` | Builds of the Zig compiler are distributed partly in source form. | 895 | 510 | 369 | 3835 | 23 |
| `std.zip` | The .ZIP File Format Specification is found here: https://pkwaredownloads.blob.core.windows.net/pem/APPNOTE.txt Note that this file uses the abbreviation "cd" for "central directory" | 11 | 12 | 7 | 78 | 0 |
| `std.zon` | ZON parsing and stringification. | 18 | 11 | 30 | 30 | 1 |
| `std.start` |  | 0 | 1 | 0 | 0 | 0 |
| `std.Options` |  | 0 | 1 | 9 | 15 | 7 |
