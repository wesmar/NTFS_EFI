;------------------------------------------------------------------------------
;
; AArch64 SetJump/LongJump for BaseLib, transcribed from
; edk2\MdePkg\Library\BaseLib\AArch64\SetJumpLongJump.asm with the two register
; layout macros expanded by hand.
;
; Why this local copy exists
; --------------------------
; The upstream file describes the saved register set with C preprocessor
; macros whose bodies are line continuations separated by ';':
;
;     #define GPR_LAYOUT                \
;             REG_PAIR (x19, x20, #0);  \
;             REG_PAIR (x21, x22, #16); \
;             ...
;
; EDK II builds it by running the file through the C preprocessor and feeding
; the result to armasm64. The preprocessor collapses each macro onto a single
; line, and ';' is a comment character in armasm64 syntax - so everything after
; the first pair is silently dropped. armasm64 still exits 0, and the resulting
; SetJump preserves only x19, x20, d8 and d9. Verified against the VS 18.9
; toolset (14.51.36231): the assembled object contained 5 instructions instead
; of the expected 14.
;
; Expanding the macros here keeps one instruction per line, which armasm64
; assembles correctly, and keeps the damage visible in source rather than in a
; preprocessor artifact.
;
; The upstream ASSERT path guarded by '#ifndef MDEPKG_NDEBUG' is omitted: these
; libraries are built with MDEPKG_NDEBUG defined, exactly as the x64 libraries
; are, so that block never survives preprocessing there either.
;
; Buffer layout (BASE_LIBRARY_JUMP_BUFFER, AArch64):
;   #0   x19, x20      #16  x21, x22      #32  x23, x24
;   #48  x25, x26      #64  x27, x28      #80  x29 (FP), x30 (LR)
;   #96  x16 (IP0, holds SP)
;   #104 d8,  d9       #120 d10, d11      #136 d12, d13      #152 d14, d15
;
; Copyright (c) 2009-2013, ARM Ltd.  All rights reserved.
; SPDX-License-Identifier: BSD-2-Clause-Patent
;
;------------------------------------------------------------------------------

  EXPORT SetJump
  EXPORT InternalLongJump
  AREA BaseLib_LowLevel, CODE, READONLY

;/**
;  Saves the current CPU context that can be restored with a call to LongJump()
;  and returns 0.
;
;  @param  JumpBuffer    A pointer to CPU context buffer.
;
;UINTN
;EFIAPI
;SetJump (
;  IN      BASE_LIBRARY_JUMP_BUFFER  *JumpBuffer  // X0
;  );
;**/
SetJump
        mov     x16, sp                 ; use IP0 so save SP
        stp     x19, x20, [x0, #0]
        stp     x21, x22, [x0, #16]
        stp     x23, x24, [x0, #32]
        stp     x25, x26, [x0, #48]
        stp     x27, x28, [x0, #64]
        stp     x29, x30, [x0, #80]     ; FP, LR
        str     x16, [x0, #96]          ; IP0
        stp     d8,  d9,  [x0, #104]
        stp     d10, d11, [x0, #120]
        stp     d12, d13, [x0, #136]
        stp     d14, d15, [x0, #152]
        mov     x0, #0
        ret

;/**
;  Restores the CPU context that was saved with SetJump(). This function never
;  returns to the caller; it resumes execution based on the state of JumpBuffer.
;
;  @param  JumpBuffer    A pointer to CPU context buffer.
;  @param  Value         The value to return when the SetJump() context is
;                        restored.
;
;VOID
;EFIAPI
;InternalLongJump (
;  IN      BASE_LIBRARY_JUMP_BUFFER  *JumpBuffer,  // X0
;  IN      UINTN                     Value         // X1
;  );
;**/
InternalLongJump
        ldp     x19, x20, [x0, #0]
        ldp     x21, x22, [x0, #16]
        ldp     x23, x24, [x0, #32]
        ldp     x25, x26, [x0, #48]
        ldp     x27, x28, [x0, #64]
        ldp     x29, x30, [x0, #80]     ; FP, LR
        ldr     x16, [x0, #96]          ; IP0
        ldp     d8,  d9,  [x0, #104]
        ldp     d10, d11, [x0, #120]
        ldp     d12, d13, [x0, #136]
        ldp     d14, d15, [x0, #152]
        mov     sp, x16
        cmp     x1, #0
        mov     x0, #1
        beq     exit
        mov     x0, x1
exit
        ; use br not ret, as ret is guaranteed to mispredict
        br      x30

  END
