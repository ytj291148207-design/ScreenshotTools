#include "WatermarkZip.h"
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#if __has_include(<archive.h>) && __has_include(<archive_entry.h>)
#include <archive.h>
#include <archive_entry.h>
#else
// The iPhoneOS SDK ships libarchive.tbd but not the C headers.
struct archive;
struct archive_entry;
struct archive *archive_read_new(void);
int archive_read_support_format_zip_seekable(struct archive *);
int archive_read_support_format_zip(struct archive *);
int archive_read_open_filename(struct archive *, const char *, size_t);
int archive_read_next_header(struct archive *, struct archive_entry **);
const char *archive_entry_pathname_utf8(struct archive_entry *);
const char *archive_entry_pathname(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
int archive_entry_is_encrypted(struct archive_entry *);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_free(struct archive *);
#define ARCHIVE_OK 0
#endif

#define WM_FILE_LIMIT (24u * 1024u * 1024u)
#define WM_TOTAL_LIMIT (256u * 1024u * 1024u)
#define WM_MAX_IMAGES 64

int STWatermarkZipExtract(const char *zipPath, const char *destDir) {
    if (!zipPath || !zipPath[0] || !destDir || !destDir[0]) return -1;
    struct stat st;
    if (stat(zipPath, &st) || !S_ISREG(st.st_mode) || st.st_size < 22) return -1;
    struct archive *a = archive_read_new();
    if (!a) return -1;
    if (archive_read_support_format_zip_seekable(a) != ARCHIVE_OK &&
        archive_read_support_format_zip(a) != ARCHIVE_OK) {
        archive_read_free(a);
        return -1;
    }
    if (archive_read_open_filename(a, zipPath, 64 * 1024) != ARCHIVE_OK) {
        archive_read_free(a);
        return -1;
    }
    mkdir(destDir, 0755);
    int count = 0;
    unsigned long long total = 0;
    struct archive_entry *entry = NULL;
    while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
        if (archive_entry_filetype(entry) != S_IFREG) continue;
        if (archive_entry_is_encrypted(entry)) continue;
        const char *path = archive_entry_pathname_utf8(entry);
        if (!path) path = archive_entry_pathname(entry);
        if (!path) continue;
        const char *dot = strrchr(path, '.');
        if (!dot || strcasecmp(dot, ".png") != 0) continue;   // only PNG images
        int64_t size = archive_entry_size(entry);
        if (size <= 0 || (uint64_t)size > WM_FILE_LIMIT) continue;
        if (count >= WM_MAX_IMAGES) break;
        char out[4096];
        snprintf(out, sizeof(out), "%s/wm-%010ld-%02d.png", destDir, (long)time(NULL), count);
        int fd = open(out, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) continue;
        char buf[65536];
        ssize_t r;
        long long written = 0;
        int ok = 1;
        while ((r = archive_read_data(a, buf, sizeof(buf))) > 0) {
            if (written + r > (long long)WM_FILE_LIMIT) { ok = 0; break; }
            ssize_t w = write(fd, buf, (size_t)r);
            if (w != r) { ok = 0; break; }
            written += r;
        }
        if (r < 0) ok = 0;
        close(fd);
        if (!ok || written <= 0) { unlink(out); continue; }
        total += (unsigned long long)written;
        if (total > WM_TOTAL_LIMIT) { unlink(out); break; }
        count++;
    }
    archive_read_free(a);
    return count;
}
