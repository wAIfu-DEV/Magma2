#include <algorithm>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <iostream>
#include <string>
#include <unordered_map>
#include <vector>

#include "llvm-c/Disassembler.h"
#include "llvm-c/Target.h"
#include "llvm/Object/Binary.h"
#include "llvm/Object/COFF.h"
#include "llvm/Object/ELFObjectFile.h"
#include "llvm/Object/ELF.h"
#include "llvm/Object/ObjectFile.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Support/raw_ostream.h"

namespace {

constexpr uint8_t kMinimumPatchBytes = 14;
constexpr uint8_t kMaximumPatchBytes = 32;
constexpr char kFooterMagic[8] = {'M', 'G', 'M', 'O', 'D', 'C', '0', '2'};

struct Candidate {
  std::string name;
  std::string signature;
  uint64_t address;
  uint64_t sectionAddress;
  uint64_t sectionSize;
  uint64_t symbolSize;
  uint64_t sectionIndex;
  llvm::StringRef contents;
};

struct HookRecord {
  std::string name;
  std::string signature;
  uint64_t rva;
  uint8_t patchBytes;
};

void appendU32(std::vector<uint8_t> &out, uint32_t value) {
  for (unsigned i = 0; i < 4; ++i)
    out.push_back(static_cast<uint8_t>(value >> (i * 8)));
}

void appendU64(std::vector<uint8_t> &out, uint64_t value) {
  for (unsigned i = 0; i < 8; ++i)
    out.push_back(static_cast<uint8_t>(value >> (i * 8)));
}

bool hasUnsafeMnemonic(llvm::StringRef text) {
  text = text.trim();
  size_t end = text.find_first_of(" \t");
  llvm::StringRef mnemonic = text.take_front(end);
  return mnemonic.starts_with("j") || mnemonic.starts_with("call") ||
         mnemonic.starts_with("loop") || mnemonic.starts_with("ret") ||
         mnemonic.starts_with("iret") || mnemonic.starts_with("xbegin") ||
         text.contains("rip");
}

bool patchWindow(LLVMDisasmContextRef disassembler, const Candidate &candidate,
                 uint8_t *patchBytes) {
  if (candidate.address < candidate.sectionAddress)
    return false;
  uint64_t offset = candidate.address - candidate.sectionAddress;
  if (offset >= candidate.sectionSize || offset >= candidate.contents.size())
    return false;

  uint64_t available = std::min(candidate.sectionSize - offset,
                                 candidate.contents.size() - offset);
  if (candidate.symbolSize != 0)
    available = std::min(available, candidate.symbolSize);
  if (available < kMinimumPatchBytes)
    return false;

  const auto *bytes = reinterpret_cast<const uint8_t *>(candidate.contents.data() + offset);
  uint64_t consumed = 0;
  char instructionText[256];
  while (consumed < available && consumed < kMaximumPatchBytes) {
    std::memset(instructionText, 0, sizeof(instructionText));
    size_t instructionBytes = LLVMDisasmInstruction(
        disassembler, const_cast<uint8_t *>(bytes + consumed),
        available - consumed, candidate.address + consumed, instructionText,
        sizeof(instructionText));
    if (instructionBytes == 0 || instructionBytes > kMaximumPatchBytes - consumed)
      return false;
    if (hasUnsafeMnemonic(instructionText))
      return false;
    consumed += instructionBytes;
    if (consumed >= kMinimumPatchBytes) {
      *patchBytes = static_cast<uint8_t>(consumed);
      return true;
    }
  }
  return false;
}

bool appendCatalog(const std::string &path,
                   const std::vector<HookRecord> &records) {
  std::ifstream input(path, std::ios::binary | std::ios::ate);
  if (!input)
    return false;
  const std::streamoff end = input.tellg();
  if (end < 0)
    return false;
  input.close();

  std::vector<uint8_t> table;
  appendU32(table, static_cast<uint32_t>(records.size()));
  for (const HookRecord &record : records) {
    table.insert(table.end(), record.name.begin(), record.name.end());
    table.push_back(0);
    table.insert(table.end(), record.signature.begin(), record.signature.end());
    table.push_back(0);
    appendU64(table, record.rva);
    table.push_back(record.patchBytes);
  }

  std::ofstream output(path, std::ios::binary | std::ios::app);
  if (!output)
    return false;
  const uint64_t tableOffset = static_cast<uint64_t>(end);
  output.write(reinterpret_cast<const char *>(table.data()),
               static_cast<std::streamsize>(table.size()));
  uint8_t offsetBytes[8];
  for (unsigned i = 0; i < 8; ++i)
    offsetBytes[i] = static_cast<uint8_t>(tableOffset >> (i * 8));
  output.write(reinterpret_cast<const char *>(offsetBytes), sizeof(offsetBytes));
  output.write(kFooterMagic, sizeof(kFooterMagic));
  return output.good();
}

} // namespace

int main(int argc, char **argv) {
  if (argc != 4) {
    llvm::errs() << "usage: modding-catalog <executable> <target-triple> <signature-map>\n";
    return 2;
  }

  std::unordered_map<std::string, std::string> signatures;
  std::ifstream signatureInput(argv[3]);
  std::string line;
  if (!signatureInput || !std::getline(signatureInput, line) ||
      line != "MGMODABI1") {
    llvm::errs() << "invalid or missing mod signature map\n";
    return 10;
  }
  while (std::getline(signatureInput, line)) {
    const size_t separator = line.find('\t');
    if (separator == std::string::npos || separator == 0 ||
        separator + 1 == line.size()) {
      llvm::errs() << "malformed record in mod signature map\n";
      return 10;
    }
    signatures[line.substr(0, separator)] = line.substr(separator + 1);
  }

  llvm::StringRef triple(argv[2]);
  if ((!triple.starts_with("x86_64-") && !triple.starts_with("amd64-")) ||
      (!triple.contains("linux") && !triple.contains("windows") &&
       !triple.contains("mingw"))) {
    llvm::errs() << "mod catalog analysis currently supports x86-64 Linux and Windows targets only\n";
    return 3;
  }

  auto binaryOrError = llvm::object::createBinary(argv[1]);
  if (!binaryOrError) {
    llvm::errs() << llvm::toString(binaryOrError.takeError()) << '\n';
    return 4;
  }
  auto *objectFile = llvm::dyn_cast<llvm::object::ObjectFile>(
      binaryOrError->getBinary());
  if (!objectFile) {
    llvm::errs() << "linked output is not a supported object image\n";
    return 5;
  }

  LLVMInitializeAllTargetInfos();
  LLVMInitializeAllTargetMCs();
  LLVMInitializeAllDisassemblers();
  LLVMDisasmContextRef disassembler =
      LLVMCreateDisasmCPUFeatures(argv[2], "generic", "", nullptr, 0,
                                  nullptr, nullptr);
  if (!disassembler) {
    llvm::errs() << "LLVM has no disassembler for " << argv[2] << '\n';
    return 6;
  }

  std::vector<Candidate> candidates;
  const auto *elf = llvm::dyn_cast<llvm::object::ELFObjectFileBase>(objectFile);
  const auto *coff = llvm::dyn_cast<llvm::object::COFFObjectFile>(objectFile);
  uint64_t imageBase = 0;
  if (coff)
    imageBase = coff->getImageBase();
  if (elf && elf->getEType() == llvm::ELF::ET_EXEC) {
    const auto *elf64 = llvm::dyn_cast<llvm::object::ELF64LEObjectFile>(objectFile);
    if (!elf64) {
      llvm::errs() << "unsupported ELF encoding for mod catalog\n";
      return 9;
    }
    auto headers = elf64->getELFFile().program_headers();
    if (!headers) {
      llvm::errs() << llvm::toString(headers.takeError()) << '\n';
      return 9;
    }
    imageBase = UINT64_MAX;
    for (const auto &header : *headers) {
      if (header.p_type == llvm::ELF::PT_LOAD) {
        uint64_t alignment = header.p_align ? header.p_align : 1;
        imageBase = std::min(imageBase, header.p_vaddr - header.p_vaddr % alignment);
      }
    }
    if (imageBase == UINT64_MAX) imageBase = 0;
  }

  for (const llvm::object::SymbolRef &symbol : objectFile->symbols()) {
    auto type = symbol.getType();
    if (!type) {
      llvm::consumeError(type.takeError());
      continue;
    }
    if (*type != llvm::object::SymbolRef::ST_Function)
      continue;
    auto name = symbol.getName();
    auto address = symbol.getAddress();
    auto sectionOrError = symbol.getSection();
    if (!name || !address || !sectionOrError) {
      if (!name) llvm::consumeError(name.takeError());
      if (!address) llvm::consumeError(address.takeError());
      if (!sectionOrError) llvm::consumeError(sectionOrError.takeError());
      continue;
    }
    if (name->empty() || *sectionOrError == objectFile->section_end())
      continue;
    auto signature = signatures.find(std::string(*name));
    // The binary pass discovers safe machine-code entries. Only symbols with
    // a compiler-produced source signature are useful to mod authors; this
    // also excludes linker and CRT startup routines.
    if (signature == signatures.end())
      continue;
    const llvm::object::SectionRef &section = **sectionOrError;
    if (!section.isText())
      continue;
    auto contents = section.getContents();
    auto sectionName = section.getName();
    if (!contents || !sectionName) {
      if (!contents) llvm::consumeError(contents.takeError());
      if (!sectionName) llvm::consumeError(sectionName.takeError());
      continue;
    }
    if (sectionName->contains(".plt") || sectionName->contains("__stubs"))
      continue;
    uint64_t size = 0;
    if (elf)
      size = llvm::object::ELFSymbolRef(symbol).getSize();
    candidates.push_back(Candidate{std::string(*name), signature->second, *address,
                                   section.getAddress(), section.getSize(),
                                   size, section.getIndex(), *contents});
  }

  std::sort(candidates.begin(), candidates.end(),
            [](const Candidate &a, const Candidate &b) {
              if (a.sectionIndex != b.sectionIndex)
                return a.sectionIndex < b.sectionIndex;
              return a.address < b.address;
            });

  std::vector<HookRecord> records;
  uint64_t previousSection = UINT64_MAX;
  uint64_t previousAddress = UINT64_MAX;
  for (size_t index = 0; index < candidates.size(); ++index) {
    Candidate &candidate = candidates[index];
    if (candidate.sectionIndex == previousSection &&
        candidate.address == previousAddress)
      continue;
    previousSection = candidate.sectionIndex;
    previousAddress = candidate.address;

    if (candidate.symbolSize == 0) {
      for (size_t next = index + 1; next < candidates.size(); ++next) {
        if (candidates[next].sectionIndex == candidate.sectionIndex &&
            candidates[next].address > candidate.address) {
          candidate.symbolSize = candidates[next].address - candidate.address;
          break;
        }
      }
    }

    uint8_t patchBytes = 0;
    if (!patchWindow(disassembler, candidate, &patchBytes))
      continue;
    records.push_back(HookRecord{candidate.name, candidate.signature,
                                 candidate.address - imageBase, patchBytes});
  }

  LLVMDisasmDispose(disassembler);
  if (records.size() > UINT32_MAX) {
    llvm::errs() << "too many hook records\n";
    return 7;
  }
  if (!appendCatalog(argv[1], records)) {
    llvm::errs() << "failed to append mod catalog to executable\n";
    return 8;
  }
  llvm::outs() << "mod catalog: " << records.size() << " patchable function(s)\n";
  return 0;
}
