// Native Gemma 4 E2B vision tower. Layout matches export_vision.py.
// Process only live patches. Padding has no contribution after the key mask.
#define ACCELERATE_NEW_LAPACK
#include <Accelerate/Accelerate.h>
#include <fcntl.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include "gemma4_native.h"

enum { D = 768, H = 64, M = 3072, AXIS = 840, BYTES = 164094920 };

static const float *take(const float **cursor, size_t n) {
    const float *start = *cursor;
    *cursor += n;
    return start;
}

static void project(int n, int in, int out, const float *x, const float *weights, float *y) {
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, n, out, in, 1,
                x, in, weights, in, 0, y, out);
}

static inline float quant(float x) {
    return fminf(127, fmaxf(-128, nearbyintf(x)));
}

// Emulate the symmetric INT8 boundaries on both sides of each projection.
// Dot products of these INT8 values are exact in the common FP32 range.
static void dense(const float **cursor, int n, int in, int out, const float *x,
                  float *y, float *scratch, float *weights) {
    const float *scales = take(cursor, 2);
    const float *channels = take(cursor, out);
    const int8_t *packed = (const int8_t *)take(cursor, in * out / 4);
    for (int i = 0; i < in * out; ++i) weights[i] = packed[i];
    const float inv = 1.f / scales[0];
    for (int i = 0; i < n * in; ++i) scratch[i] = quant(x[i] * inv);
    project(n, in, out, scratch, weights, y);
    const float factor = scales[0] / scales[1];
    for (int i = 0; i < n; ++i)
        for (int j = 0; j < out; ++j)
            y[i*out+j] = quant(y[i*out+j] * (factor * channels[j])) * scales[1];
}

static void norm(float *x, int n, int d, const float *gamma, float eps) {
    for (int i = 0; i < n; ++i, x += d) {
        float ss;
        vDSP_svesq(x, 1, &ss, d);
        float inv = 1.f / sqrtf(ss / d + eps);
        for (int j = 0; j < d; ++j) x[j] = x[j] * inv * gamma[j];
    }
}

static void attention(int n, int width, const float *freq, float *q, float *k,
                      const float *v, float *output, float *scores) {
    for (int i = 0; i < n; ++i) {
        for (int t = 0; t < 32; ++t) {
            int axis = t < 16 ? i % width : i / width;
            float a = axis * freq[t % 16], c = cosf(a), s = sinf(a);
            for (int h = 0; h < D; h += H) {
                int j = i*D + h + (t < 16 ? t : t + 16);
                float x = q[j], y = q[j+16];
                q[j] = x*c - y*s; q[j+16] = y*c + x*s;
                x = k[j]; y = k[j+16];
                k[j] = x*c - y*s; k[j+16] = y*c + x*s;
            }
        }
    }
    // The model uses RMS-normalized Q/K with no further sqrt(head_dim) divisor.
    for (int h = 0; h < D; h += H) {
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, n,n,H,1,q+h,D,k+h,D,0,scores,n);
        for (int row = 0; row < n; ++row) {
            float *p = scores + row*n;
            float mx, sum;
            vDSP_maxv(p,1,&mx,n);
            mx = -mx;
            vDSP_vsadd(p,1,&mx,p,1,n);
            vvexpf(p,p,&n);
            vDSP_sve(p,1,&sum,n);
            vDSP_vsdiv(p,1,&sum,p,1,n);
        }
        cblas_sgemm(CblasRowMajor,CblasNoTrans,CblasNoTrans,n,H,n,1,scores,n,v+h,D,0,output+h,D);
    }
}

static int encode(const float *cursor, const uint8_t *rgba, int width, int height, float *out) {
    const int nx = width/16, ny = height/16, n = nx*ny, size = n*D;
    float *mem = malloc(sizeof(float) * (15*size + n*n + D*M));
    if (!mem) return -1;
    float *x = mem, *z = x+size, *q = z+size, *k = q+size, *v = k+size, *tmp = v+size;
    float *gate = q, *up = gate+4*size, *scratch = up+4*size;
    float *scores = scratch+4*size, *weights = scores+n*n;
    for (int i = 0; i < n; ++i)
        for (int y = 0; y < 16; ++y)
            for (int j = 0; j < 16; ++j) {
                int px = ((i/nx*16 + y)*width + i%nx*16 + j)*4;
                for (int c = 0; c < 3; ++c)
                    z[i*D + (y*16+j)*3+c] = rgba[px+c] * (1.f/255);
            }
    project(n, D, D, z, take(&cursor,D*D), x);
    const float *bias = take(&cursor,D), *freq = take(&cursor,16);
    const float *px = take(&cursor,AXIS*D), *py = take(&cursor,AXIS*D);
    for (int i = 0; i < n; ++i)
        for (int j = 0; j < D; ++j)
            x[i*D+j] += bias[j] + px[i%nx*D+j] + py[i/nx*D+j];

    for (int layer = 0; layer < 16; ++layer) {
        memcpy(z,x,size*sizeof(float));
        norm(z,n,D,take(&cursor,D),1.e-6f);
        dense(&cursor,n,D,D,z,q,scratch,weights);
        dense(&cursor,n,D,D,z,k,scratch,weights);
        dense(&cursor,n,D,D,z,v,scratch,weights);
        norm(q,n*12,H,take(&cursor,H),1.e-6f);
        norm(k,n*12,H,take(&cursor,H),1.e-6f);
        norm(v,n*12,H,take(&cursor,H),1.e-6f);
        attention(n,nx,freq,q,k,v,tmp,scores);
        dense(&cursor,n,D,D,tmp,z,scratch,weights);
        norm(z,n,D,take(&cursor,D),1.e-6f);
        for (int j = 0; j < size; ++j) z[j] = (x[j] += z[j]);
        norm(z,n,D,take(&cursor,D),1.e-6f);
        dense(&cursor,n,D,M,z,gate,scratch,weights);
        dense(&cursor,n,D,M,z,up,scratch,weights);
        int count = n*M;
        for (int j = 0; j < count; ++j) {
            float a = gate[j];
            scratch[j] = 0.7978845608f * a * (1 + 0.044715f * a * a);
        }
        vvtanhf(scratch,scratch,&count);
        for (int j = 0; j < count; ++j) gate[j] *= 0.5f * (1 + scratch[j]) * up[j];
        dense(&cursor,n,M,D,gate,z,scratch,weights);
        norm(z,n,D,take(&cursor,D),1.e-6f);
        for (int j = 0; j < size; ++j) x[j] += z[j];
    }
    const int rows = n/9;
    memset(z,0,rows*D*sizeof(float));
    for (int i = 0; i < n; ++i) {
        int cell = i/nx/3*(nx/3) + (i%nx)/3;
        for (int j = 0; j < D; ++j) z[cell*D+j] += x[i*D+j] * (27.712812f/9);
    }
    const float *gamma = take(&cursor,D);
    norm(z,rows,D,gamma,1.e-30f);
    norm(z,rows,D,gamma,1.e-30f);
    project(rows,D,1536,z,take(&cursor,D*1536),out);
    memcpy(out+rows*1536,cursor,1536*sizeof(float)); // Learned end-of-image row
    free(mem);
    return rows+1;
}

int g4_vision(const char *path, const uint8_t *rgba, int width, int height, float *out) {
    if (!rgba || !out || width <= 0 || height <= 0 || width > 13440 || height > 13440 ||
        width%48 || height%48 || width/48*(height/48) > 280) return -1;
    int fd = open(path,O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    void *file = MAP_FAILED;
    if (fstat(fd,&st) == 0 && st.st_size == BYTES)
        file = mmap(NULL,BYTES,PROT_READ,MAP_PRIVATE,fd,0);
    close(fd);
    if (file == MAP_FAILED) return -1;
    int result = -1;
    if (memcmp(file,"G4VIS001",8) == 0)
        result = encode((const float *)file+2,rgba,width,height,out);
    munmap(file,BYTES);
    return result;
}
