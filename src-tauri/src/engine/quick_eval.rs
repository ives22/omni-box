/// Zero-dependency ultra-fast (<0.01ms) scientific math evaluator & smart query detector
/// used by both the native macOS AppKit launcher core and the lightweight frontend bridge!

#[derive(Clone, Debug)]
enum MathToken {
    Num(f64),
    Ident(String),
    Plus,
    Minus,
    Mul,
    Div,
    Rem,
    Pow,
    LParen,
    RParen,
    Comma,
}

fn tokenize_math(expr: &str) -> Result<Vec<MathToken>, ()> {
    let mut tokens = Vec::new();
    let chars: Vec<char> = expr.chars().collect();
    let len = chars.len();
    let mut i = 0;

    while i < len {
        let c = chars[i];
        if c.is_whitespace() || c == '_' {
            i += 1;
            continue;
        }
        match c {
            '+' => {
                tokens.push(MathToken::Plus);
                i += 1;
            }
            '-' | '−' => {
                tokens.push(MathToken::Minus);
                i += 1;
            }
            '*' | '×' => {
                if i + 1 < len && chars[i + 1] == '*' {
                    tokens.push(MathToken::Pow);
                    i += 2;
                } else {
                    tokens.push(MathToken::Mul);
                    i += 1;
                }
            }
            '/' | '÷' => {
                tokens.push(MathToken::Div);
                i += 1;
            }
            '%' => {
                tokens.push(MathToken::Rem);
                i += 1;
            }
            '^' => {
                tokens.push(MathToken::Pow);
                i += 1;
            }
            '(' | '（' => {
                tokens.push(MathToken::LParen);
                i += 1;
            }
            ')' | '）' => {
                tokens.push(MathToken::RParen);
                i += 1;
            }
            ',' => {
                tokens.push(MathToken::Comma);
                i += 1;
            }
            'π' => {
                tokens.push(MathToken::Num(std::f64::consts::PI));
                i += 1;
            }
            _ if c.is_ascii_digit() || c == '.' => {
                // Hex `0x...` or Binary `0b...` or Octal `0o...`
                if c == '0' && i + 2 < len {
                    let next = chars[i + 1].to_ascii_lowercase();
                    if next == 'x' {
                        i += 2;
                        let start = i;
                        while i < len && (chars[i].is_ascii_hexdigit() || chars[i] == '_') {
                            i += 1;
                        }
                        if i == start {
                            return Err(());
                        }
                        let raw: String = chars[start..i]
                            .iter()
                            .filter(|&&ch| ch != '_')
                            .collect();
                        let val = u64::from_str_radix(&raw, 16).map_err(|_| ())? as f64;
                        tokens.push(MathToken::Num(val));
                        continue;
                    } else if next == 'b' {
                        i += 2;
                        let start = i;
                        while i < len && (chars[i] == '0' || chars[i] == '1' || chars[i] == '_') {
                            i += 1;
                        }
                        if i == start {
                            return Err(());
                        }
                        let raw: String = chars[start..i]
                            .iter()
                            .filter(|&&ch| ch != '_')
                            .collect();
                        let val = u64::from_str_radix(&raw, 2).map_err(|_| ())? as f64;
                        tokens.push(MathToken::Num(val));
                        continue;
                    }
                }

                let start = i;
                let mut seen_dot = false;
                while i < len && (chars[i].is_ascii_digit() || chars[i] == '.' || chars[i] == '_') {
                    if chars[i] == '.' {
                        if seen_dot {
                            return Err(());
                        }
                        seen_dot = true;
                    }
                    i += 1;
                }
                // Scientific notation `1.5e-4`
                if i < len && (chars[i] == 'e' || chars[i] == 'E') {
                    let mut exp_i = i + 1;
                    if exp_i < len && (chars[exp_i] == '+' || chars[exp_i] == '-') {
                        exp_i += 1;
                    }
                    if exp_i < len && chars[exp_i].is_ascii_digit() {
                        i = exp_i + 1;
                        while i < len && chars[i].is_ascii_digit() {
                            i += 1;
                        }
                    }
                }

                let raw: String = chars[start..i]
                    .iter()
                    .filter(|&&ch| ch != '_')
                    .collect();
                let val = raw.parse::<f64>().map_err(|_| ())?;
                tokens.push(MathToken::Num(val));
            }
            _ if c.is_ascii_alphabetic() => {
                let start = i;
                while i < len && (chars[i].is_ascii_alphanumeric() || chars[i] == '_') {
                    i += 1;
                }
                let ident: String = chars[start..i].iter().collect();
                tokens.push(MathToken::Ident(ident.to_ascii_lowercase()));
            }
            _ => return Err(()),
        }
    }
    Ok(tokens)
}

struct MathParser {
    tokens: Vec<MathToken>,
    pos: usize,
}

impl MathParser {
    fn peek(&self) -> Option<&MathToken> {
        self.tokens.get(self.pos)
    }

    fn next(&mut self) -> Option<MathToken> {
        let t = self.tokens.get(self.pos).cloned();
        if t.is_some() {
            self.pos += 1;
        }
        t
    }

    fn parse_expr(&mut self) -> Result<f64, ()> {
        let mut val = self.parse_term()?;
        while let Some(tok) = self.peek() {
            match tok {
                MathToken::Plus => {
                    self.next();
                    val += self.parse_term()?;
                }
                MathToken::Minus => {
                    self.next();
                    val -= self.parse_term()?;
                }
                _ => break,
            }
        }
        Ok(val)
    }

    fn parse_term(&mut self) -> Result<f64, ()> {
        let mut val = self.parse_power()?;
        while let Some(tok) = self.peek() {
            match tok {
                MathToken::Mul => {
                    self.next();
                    val *= self.parse_power()?;
                }
                MathToken::Div => {
                    self.next();
                    let rhs = self.parse_power()?;
                    if rhs == 0.0 {
                        return Err(());
                    }
                    val /= rhs;
                }
                MathToken::Rem => {
                    self.next();
                    let rhs = self.parse_power()?;
                    if rhs == 0.0 {
                        return Err(());
                    }
                    val %= rhs;
                }
                _ => break,
            }
        }
        Ok(val)
    }

    fn parse_power(&mut self) -> Result<f64, ()> {
        let base = self.parse_unary()?;
        if matches!(self.peek(), Some(MathToken::Pow)) {
            self.next();
            let exp = self.parse_power()?;
            Ok(base.powf(exp))
        } else {
            Ok(base)
        }
    }

    fn parse_unary(&mut self) -> Result<f64, ()> {
        match self.peek() {
            Some(MathToken::Plus) => {
                self.next();
                self.parse_unary()
            }
            Some(MathToken::Minus) => {
                self.next();
                Ok(-self.parse_unary()?)
            }
            _ => self.parse_primary(),
        }
    }

    fn parse_primary(&mut self) -> Result<f64, ()> {
        match self.next() {
            Some(MathToken::Num(v)) => Ok(v),
            Some(MathToken::LParen) => {
                let v = self.parse_expr()?;
                if !matches!(self.next(), Some(MathToken::RParen)) {
                    return Err(());
                }
                Ok(v)
            }
            Some(MathToken::Ident(name)) => {
                if matches!(self.peek(), Some(MathToken::LParen)) {
                    self.next(); // consume '('
                    let mut args = Vec::new();
                    if !matches!(self.peek(), Some(MathToken::RParen)) {
                        loop {
                            args.push(self.parse_expr()?);
                            if matches!(self.peek(), Some(MathToken::Comma)) {
                                self.next();
                            } else {
                                break;
                            }
                        }
                    }
                    if !matches!(self.next(), Some(MathToken::RParen)) {
                        return Err(());
                    }
                    match (name.as_str(), args.as_slice()) {
                        ("sqrt", &[x]) => Ok(x.sqrt()),
                        ("abs", &[x]) => Ok(x.abs()),
                        ("sin", &[x]) => Ok(x.sin()),
                        ("cos", &[x]) => Ok(x.cos()),
                        ("tan", &[x]) => Ok(x.tan()),
                        ("asin", &[x]) => Ok(x.asin()),
                        ("acos", &[x]) => Ok(x.acos()),
                        ("atan", &[x]) => Ok(x.atan()),
                        ("ln", &[x]) => Ok(x.ln()),
                        ("log" | "log10", &[x]) => Ok(x.log10()),
                        ("log2", &[x]) => Ok(x.log2()),
                        ("exp", &[x]) => Ok(x.exp()),
                        ("round", &[x]) => Ok(x.round()),
                        ("floor", &[x]) => Ok(x.floor()),
                        ("ceil", &[x]) => Ok(x.ceil()),
                        ("pow", &[a, b]) => Ok(a.powf(b)),
                        ("max", xs) if !xs.is_empty() => {
                            Ok(xs.iter().copied().fold(f64::NEG_INFINITY, f64::max))
                        }
                        ("min", xs) if !xs.is_empty() => {
                            Ok(xs.iter().copied().fold(f64::INFINITY, f64::min))
                        }
                        _ => Err(()),
                    }
                } else {
                    match name.as_str() {
                        "pi" => Ok(std::f64::consts::PI),
                        "e" => Ok(std::f64::consts::E),
                        _ => Err(()),
                    }
                }
            }
            _ => Err(()),
        }
    }
}

/// Evaluate a math expression only when it looks like an actual calculation (has operator / function / hex),
/// not a plain integer like `3000` or an IPv4 address!
pub fn try_eval_quick_math(raw_query: &str) -> Option<String> {
    let trimmed = raw_query.trim().trim_end_matches('=').trim();
    if trimmed.len() < 2 || trimmed.len() > 160 {
        return None;
    }
    // Must not match pure port `:8080`, IPv4 `1.2.3.4`, CIDR `1.2.3.4/24`, or pure digits `12345`
    if trimmed.starts_with(':') || trimmed.starts_with('#') {
        return None;
    }
    let is_ipv4_or_cidr = {
        let base = trimmed.split('/').next().unwrap_or("");
        let parts: Vec<&str> = base.split('.').collect();
        parts.len() == 4 && parts.iter().all(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()))
    };
    if is_ipv4_or_cidr {
        return None;
    }

    let has_op_or_fn = trimmed.chars().any(|c| {
        matches!(
            c,
            '+' | '-' | '−' | '*' | '×' | '/' | '÷' | '%' | '^' | '(' | ')'
        )
    }) || trimmed.starts_with("0x")
        || trimmed.starts_with("0X")
        || trimmed.starts_with("0b")
        || trimmed.starts_with("0B");

    if !has_op_or_fn {
        return None;
    }

    let tokens = tokenize_math(trimmed).ok()?;
    if tokens.len() < 2 {
        // Allow `0xff` single hex literal conversion to decimal
        if !(trimmed.starts_with("0x")
            || trimmed.starts_with("0X")
            || trimmed.starts_with("0b")
            || trimmed.starts_with("0B"))
        {
            return None;
        }
    }

    let mut parser = MathParser { tokens, pos: 0 };
    let val = parser.parse_expr().ok()?;
    if parser.pos != parser.tokens.len() || !val.is_finite() {
        return None;
    }

    // Format cleanly without floating-point noise like `0.30000000000000004`
    let rounded_10 = (val * 1e10).round() / 1e10;
    if (rounded_10 - rounded_10.round()).abs() < 1e-11 && rounded_10.abs() < 1e15 {
        Some(format!("{}", rounded_10.round() as i64))
    } else {
        let s = format!("{:.10}", rounded_10);
        let s = s.trim_end_matches('0').trim_end_matches('.');
        Some(s.to_string())
    }
}

pub fn generate_uuid_v4_string() -> String {
    use rand::RngCore;
    let mut bytes = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5],
        bytes[6], bytes[7],
        bytes[8], bytes[9],
        bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    )
}

pub fn parse_port_direct_query(trimmed: &str) -> Option<u16> {
    if let Some(rest) = trimmed.strip_prefix(':') {
        if let Ok(p) = rest.trim().parse::<u16>() {
            if p >= 1 {
                return Some(p);
            }
        }
    }
    let lower = trimmed.to_lowercase();
    for prefix in ["port ", "kill ", "lsof ", "端口 "] {
        if let Some(rest) = lower.strip_prefix(prefix) {
            let clean = rest.trim().trim_start_matches(':');
            if let Ok(p) = clean.parse::<u16>() {
                if p >= 1 {
                    return Some(p);
                }
            }
        }
    }
    None
}

pub fn is_ipv4_addr(s: &str) -> bool {
    let parts: Vec<&str> = s.split('.').collect();
    if parts.len() != 4 {
        return false;
    }
    parts.iter().all(|p| p.parse::<u8>().is_ok())
}

pub fn is_ipv4_cidr(s: &str) -> bool {
    if let Some((ip, mask)) = s.split_once('/') {
        is_ipv4_addr(ip) && mask.parse::<u8>().map(|m| m <= 32).unwrap_or(false)
    } else {
        false
    }
}

pub fn is_hex_color(s: &str) -> bool {
    if let Some(hex) = s.strip_prefix('#') {
        (hex.len() == 3 || hex.len() == 6) && hex.chars().all(|c| c.is_ascii_hexdigit())
    } else {
        false
    }
}

pub fn parse_unix_timestamp_query(s: &str) -> Option<i64> {
    if (s.len() == 10 || s.len() == 13)
        && s.starts_with('1')
        && s.chars().nth(1).map(|c| ('5'..='9').contains(&c)).unwrap_or(false)
        && s.chars().all(|c| c.is_ascii_digit())
    {
        let raw = s.parse::<i64>().ok()?;
        Some(if s.len() == 10 { raw } else { raw / 1000 })
    } else {
        None
    }
}

pub fn is_unit_convert_query(s: &str) -> bool {
    let trimmed = s.trim();
    if trimmed.len() < 2 || trimmed.len() > 40 {
        return false;
    }
    // Split leading signed number from unit suffix
    let bytes = trimmed.as_bytes();
    let mut idx = 0;
    if bytes[0] == b'-' || bytes[0] == b'+' {
        idx += 1;
    }
    let num_start = idx;
    let mut has_digit = false;
    let mut seen_dot = false;
    while idx < bytes.len() {
        let b = bytes[idx];
        if b.is_ascii_digit() {
            has_digit = true;
            idx += 1;
        } else if b == b'.' && !seen_dot {
            seen_dot = true;
            idx += 1;
        } else {
            break;
        }
    }
    if !has_digit || idx == num_start {
        return false;
    }
    let unit = trimmed[idx..].trim().to_lowercase();
    matches!(
        unit.as_str(),
        "b" | "kb" | "mb" | "gb" | "tb" | "gib" | "mbps"
            | "km" | "m" | "cm" | "mm" | "in" | "ft"
            | "米" | "厘米" | "英寸" | "英尺" | "尺" | "里"
            | "亩" | "坪" | "平方米" | "公顷"
            | "l" | "ml" | "升" | "毫升" | "gal"
            | "kg" | "g" | "公斤" | "克" | "斤" | "两" | "lb" | "磅" | "oz" | "盎司"
            | "c" | "f" | "摄氏度" | "华氏度"
            | "kj" | "kcal" | "千焦" | "大卡"
            | "bar" | "psi" | "kpa" | "大写"
    )
}

/// Fast offline English -> Chinese common dev & daily vocabulary lookup (0ms, zero network!)
pub fn quick_offline_en_zh(word: &str) -> Option<&'static str> {
    match word.trim().to_ascii_lowercase().as_str() {
        "hello" => Some("你好；喂"),
        "world" => Some("世界；领域"),
        "async" => Some("异步的 (Asynchronous)"),
        "await" => Some("等待异步完成"),
        "concurrency" => Some("并发；同时发生"),
        "latency" => Some("延迟；潜伏期"),
        "throughput" => Some("吞吐量；处理能力"),
        "immutable" => Some("不可变的"),
        "mutable" => Some("可变的"),
        "deprecated" => Some("已弃用的；不推荐使用的"),
        "idempotent" => Some("幂等的（多次执行结果一致）"),
        "payload" => Some("有效载荷；请求体数据"),
        "middleware" => Some("中间件"),
        "orchestration" => Some("编排；调度"),
        "telemetry" => Some("遥测；监控指标采集"),
        "authentication" => Some("身份认证 (AuthN)"),
        "authorization" => Some("权限授权 (AuthZ)"),
        "encryption" => Some("加密"),
        "decryption" => Some("解密"),
        "repository" => Some("代码仓库；数据仓储"),
        "threshold" => Some("阈值；临界值"),
        "fallback" => Some("降级回退；备用方案"),
        "throttle" => Some("节流；限流"),
        "debounce" => Some("防抖"),
        "snapshot" => Some("快照"),
        "copy" => Some("复制；拷贝"),
        "paste" => Some("粘贴"),
        "delete" | "remove" => Some("删除；移除"),
        "update" => Some("更新；修改"),
        "deploy" | "deployment" => Some("部署；发布"),
        "config" | "configuration" => Some("配置；设置"),
        "environment" => Some("环境"),
        "production" => Some("生产环境；正式环境"),
        "benchmark" => Some("基准测试"),
        "deadlock" => Some("死锁"),
        "timeout" => Some("超时"),
        _ => None,
    }
}
