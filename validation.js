(function (global) {
  function isValidVaultUrl(value) {
    try {
      const url = new URL(value);
      return url.protocol === 'https:' && Boolean(url.hostname);
    } catch {
      return false;
    }
  }

  function formatIssues(issues) {
    if (issues.length === 1) return issues[0];
    if (issues.length === 2) return `${issues[0]} and ${issues[1]}`;
    return `${issues.slice(0, -1).join(', ')}, and ${issues.at(-1)}`;
  }

  function validateConnection({ name, url, username, credential }) {
    const issues = [];
    if (!name?.trim()) issues.push('environment name');
    if (!url?.trim()) issues.push('Vault URL');
    else if (!isValidVaultUrl(url.trim())) issues.push('valid Vault URL');
    if (!username?.trim()) issues.push('username');
    if (!credential?.trim()) issues.push('credential');
    return {
      valid: issues.length === 0,
      issues,
      message: issues.length ? `Enter ${formatIssues(issues)} before testing.` : ''
    };
  }

  global.VaultParityValidation = { isValidVaultUrl, validateConnection };
})(window);
