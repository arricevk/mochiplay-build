/// ELF header validation for downloaded native binaries (v0.28.5,
/// Go-service download crash): before any downloaded binary is
/// trusted/executed, verify magic, class, endianness and machine
/// architecture. A wrong-arch or truncated download must produce
/// a readable error, never a crash.
library;

enum ElfArch { arm64, arm, x86_64, x86, unknown }

class ElfInfo {
  const ElfInfo({
    required this.valid,
    required this.arch,
    required this.is64Bit,
    required this.reason,
  });

  final bool valid;
  final ElfArch arch;
  final bool is64Bit;
  final String reason;
}

/// Parse the ELF identification + e_machine from [bytes] (only the
/// first 20 bytes are needed). Never throws.
ElfInfo checkElf(List<int> bytes) {
  ElfInfo bad(String reason) => ElfInfo(
    valid: false,
    arch: ElfArch.unknown,
    is64Bit: false,
    reason: reason,
  );
  if (bytes.length < 20) return bad('文件太小，不是完整的 ELF 二进制');
  if (bytes[0] != 0x7f ||
      bytes[1] != 0x45 || // E
      bytes[2] != 0x4c || // L
      bytes[3] != 0x46) {
    // F
    return bad('不是 ELF 二进制（文件头不匹配，下载可能损坏或是网页）');
  }
  final elfClass = bytes[4];
  if (elfClass != 1 && elfClass != 2) return bad('ELF 类别异常：$elfClass');
  final is64 = elfClass == 2;
  final littleEndian = bytes[5] == 1;
  final machine = littleEndian
      ? bytes[18] | (bytes[19] << 8)
      : (bytes[18] << 8) | bytes[19];
  final arch = switch (machine) {
    183 => ElfArch.arm64, // EM_AARCH64
    40 => ElfArch.arm, // EM_ARM
    62 => ElfArch.x86_64, // EM_X86_64
    3 => ElfArch.x86, // EM_386
    _ => ElfArch.unknown,
  };
  if (arch == ElfArch.unknown) {
    return ElfInfo(
      valid: false,
      arch: arch,
      is64Bit: is64,
      reason: '未知 ELF 架构（e_machine=$machine）',
    );
  }
  return ElfInfo(valid: true, arch: arch, is64Bit: is64, reason: 'ELF 校验通过');
}

/// Whether [bytes] is an ELF binary for [expected] (default arm64,
/// this app's ABI). Returns a readable error or null when usable.
String? elfArchError(List<int> bytes, {ElfArch expected = ElfArch.arm64}) {
  final info = checkElf(bytes);
  if (!info.valid) return info.reason;
  if (info.arch != expected) {
    return '二进制架构不匹配：文件是 ${info.arch.name}，'
        '本机需要 ${expected.name}，已拒绝执行';
  }
  return null;
}
