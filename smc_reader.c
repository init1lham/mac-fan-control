// smc_reader.c — read/write Apple SMC fan data via IOKit
//
// Usage:
//   smc_reader                   → read all fans, print JSON
//   smc_reader set <N> <RPM>     → set fan N to RPM (needs root)
//   smc_reader auto              → return ALL fans to auto (needs root)
//   smc_reader auto <N>          → return fan N to auto (needs root)
//
// Compile:
//   clang -framework IOKit -framework CoreFoundation -o smc_reader smc_reader.c

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <IOKit/IOKitLib.h>

#define IOSERVICE_SMC    "AppleSMC"
#define KERNEL_INDEX_SMC 2
#define CMD_READ_KEYINFO 9
#define CMD_READ_BYTES   5
#define CMD_WRITE_BYTES  6

/* ── struct layout (matches AppleSMC driver exactly) ─────────────────────── */

typedef struct { uint8_t major,minor,build,reserved; uint16_t release; } SMCVersion;
typedef struct { uint16_t version,length; uint32_t cpuPLimit,gpuPLimit,memPLimit; } SMCPLimitData;
typedef struct { uint32_t dataSize,dataType; uint8_t dataAttributes; } SMCKeyInfoData;

typedef struct {
    uint32_t       key;
    SMCVersion     vers;
    SMCPLimitData  pLimitData;
    SMCKeyInfoData keyInfo;
    uint8_t        result, status, data8;
    uint32_t       data32;
    uint8_t        bytes[32];
} SMCKeyData;

static io_connect_t gConn = 0;

/* ── helpers ─────────────────────────────────────────────────────────────── */

static uint32_t fourCC(const char *s) {
    return ((uint32_t)(uint8_t)s[0]<<24)|((uint32_t)(uint8_t)s[1]<<16)
          |((uint32_t)(uint8_t)s[2]<< 8)| (uint32_t)(uint8_t)s[3];
}

static kern_return_t smcCall(SMCKeyData *in, SMCKeyData *out) {
    size_t sz = sizeof(SMCKeyData);
    return IOConnectCallStructMethod(gConn, KERNEL_INDEX_SMC, in, sz, out, &sz);
}

static int smcKeyInfo(uint32_t key, uint32_t *sz, uint32_t *tp) {
    SMCKeyData in={0}, out={0};
    in.key = key; in.data8 = CMD_READ_KEYINFO;
    if (smcCall(&in,&out)!=KERN_SUCCESS || out.result!=0) return -1;
    *sz = out.keyInfo.dataSize; *tp = out.keyInfo.dataType; return 0;
}

static int smcReadKey(uint32_t key, uint32_t sz, uint8_t *buf) {
    SMCKeyData in={0}, out={0};
    in.key=key; in.keyInfo.dataSize=sz; in.data8=CMD_READ_BYTES;
    if (smcCall(&in,&out)!=KERN_SUCCESS || out.result!=0) return -1;
    memcpy(buf, out.bytes, sz<32?sz:32); return 0;
}

static int smcWriteKey(uint32_t key, uint32_t sz, const uint8_t *buf) {
    SMCKeyData in={0}, out={0};
    in.key=key; in.keyInfo.dataSize=sz; in.data8=CMD_WRITE_BYTES;
    memcpy(in.bytes, buf, sz<32?sz:32);
    if (smcCall(&in,&out)!=KERN_SUCCESS || out.result!=0) return -1;
    return 0;
}

static double decodeRPM(const uint8_t *b, uint32_t tp, uint32_t sz) {
    if (tp==fourCC("flt ") && sz>=4) { float f; memcpy(&f,b,4); return (double)f; }
    if ((tp==fourCC("fp2e")||tp==fourCC("fpe2")) && sz>=2)
        return (((uint16_t)b[0]<<8)|b[1]) / 4.0;
    if (sz>=2) { uint16_t r=(((uint16_t)b[0]<<8)|b[1]); if(r>0&&r<20000) return r; }
    return -1.0;
}

static double readRPMKey(const char *key4) {
    uint32_t sz=0,tp=0; uint8_t buf[32]={0};
    if (smcKeyInfo(fourCC(key4),&sz,&tp)!=0||smcReadKey(fourCC(key4),sz,buf)!=0) return -1.0;
    return decodeRPM(buf,tp,sz);
}

/* open SMC — pass 1 to require root (for writes) */
static int smcOpen(int needRoot) {
    io_service_t svc = IOServiceGetMatchingService(
        kIOMainPortDefault, IOServiceMatching(IOSERVICE_SMC));
    if (!svc) return -1;
    kern_return_t r = IOServiceOpen(svc, mach_task_self_, 0, &gConn);
    IOObjectRelease(svc);
    if (r != KERN_SUCCESS) return -1;
    if (needRoot && geteuid() != 0) {
        fprintf(stderr, "{\"error\":\"root required for SMC write\"}\n");
        IOServiceClose(gConn); return -1;
    }
    return 0;
}

/* ── fan override via F[n]Md (M1/Apple Silicon) ─────────────────────────── */
/*
 * On Apple Silicon, the traditional FS! key doesn't exist.
 * Instead each fan has its own mode byte: F0Md, F1Md, ...
 *   0x00 = automatic (thermal management)
 *   0x01 = manual  (use F[n]Tg as target)
 * Values take ~1-2s to commit in the SMC firmware.
 */
static int setFanOverride(int fanIdx, int enable) {
    char mdKey[5]; snprintf(mdKey, 5, "F%dMd", fanIdx);
    uint8_t val = enable ? 0x01 : 0x00;
    return smcWriteKey(fourCC(mdKey), 1, &val);
}

/* Read override state for a fan (0=auto, 1=manual) */
static int getFanOverride(int fanIdx) {
    char mdKey[5]; snprintf(mdKey, 5, "F%dMd", fanIdx);
    uint32_t sz=0, tp=0; uint8_t buf[32]={0};
    if (smcKeyInfo(fourCC(mdKey),&sz,&tp)!=0 || smcReadKey(fourCC(mdKey),sz,buf)!=0)
        return 0;
    return buf[0] != 0;
}

/* ── sp78 (signed 8.8 fixed-point) temperature decode ───────────────────── */

static double decodeSP78(const uint8_t *b, uint32_t sz) {
    if (sz < 2) return -1.0;
    int16_t raw = (int16_t)(((uint16_t)b[0] << 8) | b[1]);
    return raw / 256.0;
}

/* Try common CPU temperature SMC keys; return first plausible reading */
static double readCPUTemp(void) {
    static const char *keys[] = {
        /* Apple Silicon M1/M2/M3 efficiency + performance clusters */
        "Tp01","Tp05","Tp09","Tp0D","Tp0H","Tp0L","Tp0P","Tp0X","Tp0b",
        "Tp21","Tp25","Tp29","Tp2D","TaLP","TaHP",
        /* Intel CPU die / proximity / PECI */
        "TC0P","TC0D","TCXC","TC1C","TC2C","TA0P","TA1P",
        NULL
    };
    for (int i = 0; keys[i]; i++) {
        uint32_t sz=0, tp=0; uint8_t buf[32]={0};
        if (smcKeyInfo(fourCC(keys[i]),&sz,&tp)!=0) continue;
        if (smcReadKey(fourCC(keys[i]),sz,buf)!=0) continue;
        double v = -1.0;
        if (tp == fourCC("sp78"))              v = decodeSP78(buf, sz);
        else if (tp == fourCC("flt ") && sz>=4) { float f; memcpy(&f,buf,4); v=(double)f; }
        if (v > 5.0 && v < 120.0) return v;
    }
    return -1.0;
}

/* ── main ────────────────────────────────────────────────────────────────── */

int main(int argc, char *argv[]) {

    /* ── SET mode: smc_reader set <fanIdx> <rpm> ─────────────────────────── */
    if (argc >= 4 && strcmp(argv[1],"set")==0) {
        if (smcOpen(1) != 0) return 1;

        int   fanIdx    = atoi(argv[2]);
        double targetRPM = atof(argv[3]);

        /* clamp to sensible range */
        if (targetRPM < 1000) targetRPM = 1000;
        if (targetRPM > 7000) targetRPM = 7000;

        char tgKey[5]; snprintf(tgKey,5,"F%dTg",fanIdx);

        uint32_t sz=0, tp=0;
        if (smcKeyInfo(fourCC(tgKey),&sz,&tp)!=0) {
            printf("{\"error\":\"key F%dTg not found\"}\n", fanIdx);
            IOServiceClose(gConn); return 1;
        }

        uint8_t buf[32]={0};
        if (tp == fourCC("flt ")) {
            float f = (float)targetRPM; memcpy(buf,&f,4);
        } else {
            /* fp2e: rpm * 4 as uint16, big-endian */
            uint16_t raw = (uint16_t)(targetRPM * 4.0);
            buf[0]=(raw>>8)&0xFF; buf[1]=raw&0xFF;
        }

        if (smcWriteKey(fourCC(tgKey), sz, buf) != 0) {
            printf("{\"error\":\"write to F%dTg failed\"}\n", fanIdx);
            IOServiceClose(gConn); return 1;
        }

        /* enable manual override for this fan via F[n]Md */
        setFanOverride(fanIdx, 1);

        printf("{\"ok\":true,\"fan\":%d,\"target\":%.0f}\n", fanIdx, targetRPM);
        IOServiceClose(gConn); return 0;
    }

    /* ── AUTO mode: smc_reader auto [fanIdx] ─────────────────────────────── */
    if (argc >= 2 && strcmp(argv[1],"auto")==0) {
        if (smcOpen(1) != 0) return 1;

        uint32_t sz2=0, tp2=0; uint8_t buf2[32]={0};
        int numFans2 = 2; /* default; try to read FNum */
        if (smcKeyInfo(fourCC("FNum"),&sz2,&tp2)==0 && smcReadKey(fourCC("FNum"),sz2,buf2)==0)
            numFans2 = buf2[0];

        int from = 0, to = numFans2 - 1;
        if (argc >= 3) { from = to = atoi(argv[2]); }

        for (int i = from; i <= to; i++) {
            /* disable override */
            setFanOverride(i, 0);
            /* reset target to 0 so SMC takes full control */
            char tgKey[5]; snprintf(tgKey,5,"F%dTg",i);
            float zero = 0.0f;
            smcWriteKey(fourCC(tgKey), 4, (uint8_t*)&zero);
        }

        if (argc >= 3)
            printf("{\"ok\":true,\"mode\":\"auto\",\"fan\":%d}\n", atoi(argv[2]));
        else
            printf("{\"ok\":true,\"mode\":\"auto\",\"fan\":\"all\"}\n");

        IOServiceClose(gConn); return 0;
    }

    /* ── READ mode (default) ─────────────────────────────────────────────── */
    if (smcOpen(0) != 0) {
        printf("{\"error\":\"SMC open failed\"}\n"); return 1;
    }

    uint32_t sz=0, tp=0; uint8_t buf[32]={0};
    if (smcKeyInfo(fourCC("FNum"),&sz,&tp)!=0||smcReadKey(fourCC("FNum"),sz,buf)!=0) {
        printf("{\"fans\":[]}\n"); IOServiceClose(gConn); return 0;
    }
    int numFans = (int)buf[0];

    printf("{\"fans\":[\n");
    for (int i=0; i<numFans; i++) {
        char acKey[5],mnKey[5],mxKey[5],tgKey[5];
        snprintf(acKey,5,"F%dAc",i); snprintf(mnKey,5,"F%dMn",i);
        snprintf(mxKey,5,"F%dMx",i); snprintf(tgKey,5,"F%dTg",i);

        double rpm = readRPMKey(acKey);
        double mn  = readRPMKey(mnKey); if (mn  <=0) mn  = 1000.0;
        double mx  = readRPMKey(mxKey); if (mx  <=0) mx  = 6500.0;
        double tgt = readRPMKey(tgKey);

        double pct = (rpm>=0 && mx>mn) ? (rpm-mn)/(mx-mn)*100.0 : 0.0;
        if (pct<0) pct=0; if (pct>100) pct=100;

        /* manual = F[n]Md != 0 */
        int manual = getFanOverride(i);

        printf("  {\"name\":\"Fan %d\",\"rpm\":%.1f,\"min\":%.1f,\"max\":%.1f,"
               "\"target\":%.1f,\"pct\":%.2f,\"manual\":%s}%s\n",
               i, rpm, mn, mx, tgt, pct,
               manual ? "true" : "false",
               (i<numFans-1)?",":"");
    }
    double tempC = readCPUTemp();
    if (tempC > 0)
        printf("],\"temp\":%.1f}\n", tempC);
    else
        printf("]}\n");
    IOServiceClose(gConn); return 0;
}
