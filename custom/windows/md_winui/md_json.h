#pragma once

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

struct MdJsonValue {
  enum class Type {
    kNull,
    kBool,
    kInt,
    kDouble,
    kString,
    kArray,
    kObject,
  };

  Type type = Type::kNull;
  bool bool_val = false;
  int64_t int_val = 0;
  double double_val = 0.0;
  std::string string_val;
  std::vector<MdJsonValue> array_val;
  std::map<std::string, MdJsonValue> object_val;

  bool operator==(const MdJsonValue& other) const {
    return type == other.type && bool_val == other.bool_val &&
           int_val == other.int_val && double_val == other.double_val &&
           string_val == other.string_val && array_val == other.array_val &&
           object_val == other.object_val;
  }

  bool IsNull() const { return type == Type::kNull; }
  bool IsBool() const { return type == Type::kBool; }
  bool IsInt() const { return type == Type::kInt; }
  bool IsNumber() const { return type == Type::kInt || type == Type::kDouble; }
  bool IsString() const { return type == Type::kString; }
  bool IsArray() const { return type == Type::kArray; }
  bool IsObject() const { return type == Type::kObject; }

  int64_t AsInt(int64_t fallback = 0) const {
    if (type == Type::kInt) return int_val;
    if (type == Type::kDouble) return static_cast<int64_t>(double_val);
    return fallback;
  }

  double AsDouble(double fallback = 0.0) const {
    if (type == Type::kDouble) return double_val;
    if (type == Type::kInt) return static_cast<double>(int_val);
    return fallback;
  }

  const MdJsonValue* Find(std::string_view key) const {
    if (type != Type::kObject) {
      return nullptr;
    }
    auto it = object_val.find(std::string(key));
    return it == object_val.end() ? nullptr : &it->second;
  }

  bool GetBool(std::string_view key, bool fallback = false) const {
    const MdJsonValue* v = Find(key);
    return (v && v->type == Type::kBool) ? v->bool_val : fallback;
  }

  int64_t GetInt(std::string_view key, int64_t fallback = 0) const {
    const MdJsonValue* v = Find(key);
    if (!v) return fallback;
    if (v->type == Type::kInt) return v->int_val;
    if (v->type == Type::kDouble) return static_cast<int64_t>(v->double_val);
    return fallback;
  }

  double GetDouble(std::string_view key, double fallback = 0.0) const {
    const MdJsonValue* v = Find(key);
    if (!v) return fallback;
    if (v->type == Type::kDouble) return v->double_val;
    if (v->type == Type::kInt) return static_cast<double>(v->int_val);
    return fallback;
  }

  std::string GetString(std::string_view key,
                        std::string_view fallback = {}) const {
    const MdJsonValue* v = Find(key);
    return (v && v->type == Type::kString) ? v->string_val
                                           : std::string(fallback);
  }

  void Clear() noexcept {
    type = Type::kNull;
    bool_val = false;
    int_val = 0;
    double_val = 0.0;
    string_val.clear();
    array_val.clear();
    object_val.clear();
  }
};

inline std::string MdJsonEscape(std::string_view input) {
  std::string out;
  out.reserve(input.size() + 8);
  for (unsigned char c : input) {
    switch (c) {
      case '"':
        out += "\\\"";
        break;
      case '\\':
        out += "\\\\";
        break;
      case '\b':
        out += "\\b";
        break;
      case '\f':
        out += "\\f";
        break;
      case '\n':
        out += "\\n";
        break;
      case '\r':
        out += "\\r";
        break;
      case '\t':
        out += "\\t";
        break;
      default:
        if (c < 0x20) {
          char hex[7];
          std::snprintf(hex, sizeof(hex), "\\u%04x", c);
          out += hex;
        } else {
          out.push_back(static_cast<char>(c));
        }
        break;
    }
  }
  return out;
}

inline void MdJsonStringifyInto(const MdJsonValue& v, std::string* out) {
  switch (v.type) {
    case MdJsonValue::Type::kNull:
      *out += "null";
      break;
    case MdJsonValue::Type::kBool:
      *out += (v.bool_val ? "true" : "false");
      break;
    case MdJsonValue::Type::kInt:
      *out += std::to_string(v.int_val);
      break;
    case MdJsonValue::Type::kDouble: {
      if (!std::isfinite(v.double_val)) {
        *out += "null";
      } else {
        char buf[64];
        std::snprintf(buf, sizeof(buf), "%.17g", v.double_val);
        *out += buf;
      }
      break;
    }
    case MdJsonValue::Type::kString:
      out->push_back('"');
      *out += MdJsonEscape(v.string_val);
      out->push_back('"');
      break;
    case MdJsonValue::Type::kArray:
      out->push_back('[');
      for (size_t i = 0; i < v.array_val.size(); ++i) {
        if (i > 0) out->push_back(',');
        MdJsonStringifyInto(v.array_val[i], out);
      }
      out->push_back(']');
      break;
    case MdJsonValue::Type::kObject:
      out->push_back('{');
      bool first = true;
      for (const auto& kv : v.object_val) {
        if (!first) out->push_back(',');
        first = false;
        out->push_back('"');
        *out += MdJsonEscape(kv.first);
        *out += "\":";
        MdJsonStringifyInto(kv.second, out);
      }
      out->push_back('}');
      break;
  }
}

inline std::string MdJsonStringify(const MdJsonValue& v) {
  std::string out;
  MdJsonStringifyInto(v, &out);
  return out;
}

namespace md_json_detail {

inline void AppendUtf8CodePoint(uint32_t cp, std::string* out) {
  if (cp <= 0x7F) {
    out->push_back(static_cast<char>(cp));
  } else if (cp <= 0x7FF) {
    out->push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else if (cp <= 0xFFFF) {
    out->push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else if (cp <= 0x10FFFF) {
    out->push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  }
}

class Parser {
 public:
  explicit Parser(std::string_view src) : src_(src) {}

  bool Parse(MdJsonValue* out) {
    SkipWs();
    if (!ParseValue(out, 0)) return false;
    SkipWs();
    return pos_ == src_.size();
  }

 private:
  static constexpr int kMaxDepth = 64;

  void SkipWs() {
    while (pos_ < src_.size()) {
      char c = src_[pos_];
      if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
        ++pos_;
      } else {
        break;
      }
    }
  }

  bool Consume(std::string_view lit) {
    if (src_.substr(pos_, lit.size()) == lit) {
      pos_ += lit.size();
      return true;
    }
    return false;
  }

  bool ParseHex4(uint16_t* out) {
    if (pos_ + 4 > src_.size()) return false;
    uint16_t val = 0;
    for (int i = 0; i < 4; ++i) {
      char c = src_[pos_ + i];
      uint16_t d = 0;
      if (c >= '0' && c <= '9') {
        d = static_cast<uint16_t>(c - '0');
      } else if (c >= 'a' && c <= 'f') {
        d = static_cast<uint16_t>(10 + (c - 'a'));
      } else if (c >= 'A' && c <= 'F') {
        d = static_cast<uint16_t>(10 + (c - 'A'));
      } else {
        return false;
      }
      val = static_cast<uint16_t>((val << 4) | d);
    }
    pos_ += 4;
    *out = val;
    return true;
  }

  bool ParseString(std::string* out) {
    if (pos_ >= src_.size() || src_[pos_] != '"') return false;
    ++pos_;
    out->clear();
    while (pos_ < src_.size()) {
      char c = src_[pos_++];
      if (c == '"') return true;
      if (static_cast<unsigned char>(c) < 0x20) return false;
      if (c != '\\') {
        out->push_back(c);
        continue;
      }
      if (pos_ >= src_.size()) return false;
      char esc = src_[pos_++];
      switch (esc) {
        case '"':
          out->push_back('"');
          break;
        case '\\':
          out->push_back('\\');
          break;
        case '/':
          out->push_back('/');
          break;
        case 'b':
          out->push_back('\b');
          break;
        case 'f':
          out->push_back('\f');
          break;
        case 'n':
          out->push_back('\n');
          break;
        case 'r':
          out->push_back('\r');
          break;
        case 't':
          out->push_back('\t');
          break;
        case 'u': {
          uint16_t u1 = 0;
          if (!ParseHex4(&u1)) return false;
          uint32_t cp = u1;
          if (u1 >= 0xD800 && u1 <= 0xDBFF) {
            if (pos_ + 2 <= src_.size() && src_[pos_] == '\\' &&
                src_[pos_ + 1] == 'u') {
              pos_ += 2;
              uint16_t u2 = 0;
              if (!ParseHex4(&u2) || u2 < 0xDC00 || u2 > 0xDFFF) return false;
              cp = 0x10000u +
                   ((static_cast<uint32_t>(u1 - 0xD800) << 10) |
                    static_cast<uint32_t>(u2 - 0xDC00));
            } else {
              return false;
            }
          }
          AppendUtf8CodePoint(cp, out);
          break;
        }
        default:
          return false;
      }
    }
    return false;
  }

  bool ParseNumber(MdJsonValue* out) {
    size_t start = pos_;
    if (pos_ < src_.size() && src_[pos_] == '-') ++pos_;
    if (pos_ >= src_.size()) return false;
    if (src_[pos_] == '0') {
      ++pos_;
    } else if (src_[pos_] >= '1' && src_[pos_] <= '9') {
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    } else {
      return false;
    }

    bool is_float = false;
    if (pos_ < src_.size() && src_[pos_] == '.') {
      is_float = true;
      ++pos_;
      if (pos_ >= src_.size() || src_[pos_] < '0' || src_[pos_] > '9') {
        return false;
      }
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    }
    if (pos_ < src_.size() && (src_[pos_] == 'e' || src_[pos_] == 'E')) {
      is_float = true;
      ++pos_;
      if (pos_ < src_.size() && (src_[pos_] == '+' || src_[pos_] == '-')) {
        ++pos_;
      }
      if (pos_ >= src_.size() || src_[pos_] < '0' || src_[pos_] > '9') {
        return false;
      }
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    }

    std::string token(src_.substr(start, pos_ - start));
    char* end = nullptr;
    if (!is_float) {
      long long iv = std::strtoll(token.c_str(), &end, 10);
      if (end && *end == '\0') {
        out->type = MdJsonValue::Type::kInt;
        out->int_val = static_cast<int64_t>(iv);
        return true;
      }
    }
    double dv = std::strtod(token.c_str(), &end);
    if (!end || *end != '\0' || !std::isfinite(dv)) return false;
    out->type = MdJsonValue::Type::kDouble;
    out->double_val = dv;
    return true;
  }

  bool ParseValue(MdJsonValue* out, int depth) {
    if (depth > kMaxDepth || pos_ >= src_.size()) return false;
    char c = src_[pos_];
    if (c == '"') {
      out->type = MdJsonValue::Type::kString;
      return ParseString(&out->string_val);
    }
    if (c == '{') {
      ++pos_;
      out->type = MdJsonValue::Type::kObject;
      out->object_val.clear();
      SkipWs();
      if (pos_ < src_.size() && src_[pos_] == '}') {
        ++pos_;
        return true;
      }
      while (true) {
        SkipWs();
        std::string key;
        if (!ParseString(&key)) return false;
        SkipWs();
        if (pos_ >= src_.size() || src_[pos_] != ':') return false;
        ++pos_;
        SkipWs();
        MdJsonValue val;
        if (!ParseValue(&val, depth + 1)) return false;
        out->object_val[std::move(key)] = std::move(val);
        SkipWs();
        if (pos_ >= src_.size()) return false;
        if (src_[pos_] == '}') {
          ++pos_;
          return true;
        }
        if (src_[pos_] != ',') return false;
        ++pos_;
      }
    }
    if (c == '[') {
      ++pos_;
      out->type = MdJsonValue::Type::kArray;
      out->array_val.clear();
      SkipWs();
      if (pos_ < src_.size() && src_[pos_] == ']') {
        ++pos_;
        return true;
      }
      while (true) {
        SkipWs();
        MdJsonValue elem;
        if (!ParseValue(&elem, depth + 1)) return false;
        out->array_val.push_back(std::move(elem));
        SkipWs();
        if (pos_ >= src_.size()) return false;
        if (src_[pos_] == ']') {
          ++pos_;
          return true;
        }
        if (src_[pos_] != ',') return false;
        ++pos_;
      }
    }
    if (c == 't' && Consume("true")) {
      out->type = MdJsonValue::Type::kBool;
      out->bool_val = true;
      return true;
    }
    if (c == 'f' && Consume("false")) {
      out->type = MdJsonValue::Type::kBool;
      out->bool_val = false;
      return true;
    }
    if (c == 'n' && Consume("null")) {
      out->type = MdJsonValue::Type::kNull;
      return true;
    }
    if (c == '-' || (c >= '0' && c <= '9')) {
      return ParseNumber(out);
    }
    return false;
  }

  std::string_view src_;
  size_t pos_ = 0;
};

}  // namespace md_json_detail

inline bool MdJsonParse(std::string_view input, MdJsonValue* out) {
  if (!out) return false;
  *out = MdJsonValue{};
  md_json_detail::Parser parser(input);
  return parser.Parse(out);
}

inline bool MdBase64Decode(std::string_view input, std::vector<uint8_t>* out) {
  if (!out) return false;
  out->clear();
  if (input.empty()) return true;

  auto decode_char = [](unsigned char c) -> int {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return 26 + (c - 'a');
    if (c >= '0' && c <= '9') return 52 + (c - '0');
    if (c == '+' || c == '-') return 62;
    if (c == '/' || c == '_') return 63;
    return -1;
  };

  out->reserve((input.size() * 3) / 4);
  uint32_t acc = 0;
  int bits = 0;
  for (unsigned char c : input) {
    if (c == '=' || c == ' ' || c == '\r' || c == '\n' || c == '\t') {
      continue;
    }
    int v = decode_char(c);
    if (v < 0) return false;
    acc = (acc << 6) | static_cast<uint32_t>(v);
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out->push_back(static_cast<uint8_t>((acc >> bits) & 0xFFu));
    }
  }
  return true;
}
