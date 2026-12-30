# treemap - directory tree with sizes

![treemap screenshot](img/img.png)

treemap recursively lists directory contents as a tree with
human-readable file sizes (B/KB/MB/GB). Optionally generates
an HTML page with an SVG pie chart.


## Dependencies

None. Linux only.


## Building

Requires zig 0.18 (tested with 0.18.0-dev.252). Adjust the
path to your zig binary:

	$ /path/to/zig build --release=small

The binary is at zig-out/bin/treemap. To install system-wide:

	$ /path/to/zig build --release=small --prefix /usr/local

For a debug build:

	$ /path/to/zig build

To run tests:

	$ /path/to/zig test src/main.zig


## Usage

	treemap [--html] [--help] [path]

Path defaults to the current directory. Entries are sorted by
size, largest first.

Directories on other filesystems are listed but not entered.
Symlinks are not followed; they count as the size of the link
itself. Unreadable entries count as 0 B.

With --html, writes treemap.html in the current directory
containing a pie chart and nested tree view.


## License

MIT
