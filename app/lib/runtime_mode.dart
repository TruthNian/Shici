/// A diagnostic build has its own data and device credentials.
/// Release builds do not set this flag.
const isQaBuild = bool.fromEnvironment('SHICI_QA');
const appTitle = isQaBuild ? '拾词 · 验证' : '拾词';
