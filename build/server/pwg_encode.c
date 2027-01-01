/* PWG Raster 行压缩编码器（给 print_server.py 用，Windows DLL）
 * 输入：一张整页位图（灰度 1 字节/像素 或 RGB 3 字节/像素）
 * 输出：PWG Raster 页数据（不含 1796 字节页头），与 Python 旧实现逐字节一致
 *
 * 构建（在 Linux / 云主机上交叉编译）：
 *   zig cc -target x86_64-windows-gnu -shared -O2 pwg_encode.c -o pwg_encode.dll
 */
#include <stdint.h>
#include <string.h>

static inline int px_same(const uint8_t *a, const uint8_t *b, int bpp) {
    return a[0] == b[0] && (bpp == 1 || (a[1] == b[1] && a[2] == b[2]));
}

/* 输出一段“字面量”像素：每 128 像素一个块，控制字节 (257 - 块像素数) & 0xFF */
static int emit_literal(uint8_t *out, int op, int ocap,
                        const uint8_t *pix, int count_pix, int bpp) {
    int remain = count_pix;
    const uint8_t *p = pix;
    while (remain > 0) {
        int c = remain > 128 ? 128 : remain;
        int need = 1 + c * bpp;
        if (op + need > ocap) return -1;
        out[op++] = (uint8_t)((257 - c) & 0xFF);
        memcpy(out + op, p, (size_t)c * bpp);
        op += c * bpp;
        p += (size_t)c * bpp;
        remain -= c;
    }
    return op;
}

/* 编码一行（已去掉“与上一行相同”的行重复前缀） */
static int encode_row(const uint8_t *row, int w, int bpp,
                      uint8_t *out, int op, int ocap) {
    int x = 0;
    while (x < w) {
        int s = x;
        const uint8_t *p0 = row + (size_t)s * bpp;
        x++;
        while (x < w && px_same(row + (size_t)x * bpp, p0, bpp)) x++;
        int len = x - s;
        if (len >= 2) {
            int rem = len;
            while (rem > 0) {
                int c = rem > 128 ? 128 : rem;
                if (op + 1 + bpp > ocap) return -1;
                out[op++] = (uint8_t)(c - 1);
                memcpy(out + op, p0, (size_t)bpp);
                op += bpp;
                rem -= c;
            }
        } else {
            /* 长度 1 的游程会和后面连续的“长度 1”游程合并成一段字面量 */
            int lit_start = s;
            int lit_pix = 1;
            for (;;) {
                if (lit_pix == 128 || x >= w) {
                    op = emit_literal(out, op, ocap,
                                      row + (size_t)lit_start * bpp, lit_pix, bpp);
                    if (op < 0) return -1;
                    break;
                }
                int s2 = x;
                const uint8_t *q0 = row + (size_t)s2 * bpp;
                int x2 = x + 1;
                while (x2 < w && px_same(row + (size_t)x2 * bpp, q0, bpp)) x2++;
                int l2 = x2 - s2;
                if (l2 == 1) {
                    lit_pix++;
                    x = x2;
                } else {
                    op = emit_literal(out, op, ocap,
                                      row + (size_t)lit_start * bpp, lit_pix, bpp);
                    if (op < 0) return -1;
                    /* x 留在 s2，交给外层循环去编码这一段重复游程 */
                    break;
                }
            }
        }
    }
    return op;
}

/* 返回值：写入的字节数；-1 表示输出缓冲不够大 */
int pwg_encode_page(const uint8_t *src, int w, int h, int bpp,
                    uint8_t *out, int ocap) {
    if (!src || !out || w <= 0 || h <= 0 || (bpp != 1 && bpp != 3)) return -1;
    int op = 0;
    int prev_y = -1;
    int run = 0;
    int prefix_pos = 0;
    const size_t rowbytes = (size_t)w * (size_t)bpp;

    for (int y = 0; y < h; y++) {
        const uint8_t *row = src + (size_t)y * rowbytes;
        if (prev_y >= 0 && run < 256 &&
            memcmp(row, src + (size_t)prev_y * rowbytes, rowbytes) == 0) {
            run++;
            continue;
        }
        if (prev_y >= 0) {
            out[prefix_pos] = (uint8_t)(run - 1);
        }
        if (op + 1 > ocap) return -1;
        prefix_pos = op;
        out[op++] = 0; /* 行重复次数，等下次换行时回填 */
        prev_y = y;
        run = 1;

        op = encode_row(row, w, bpp, out, op, ocap);
        if (op < 0) return -1;
    }
    if (prev_y >= 0) {
        out[prefix_pos] = (uint8_t)(run - 1);
    }
    return op;
}