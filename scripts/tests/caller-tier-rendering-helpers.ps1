#requires -Version 7.0

function ConvertTo-CallerTierXmlLiteral {
  param([Parameter(Mandatory)][string] $Name)
  [Newtonsoft.Json.JsonConvert]::SerializeObject($Name).Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;')
}

function Get-CallerTierCommentLabel {
  param([Parameter(Mandatory)][string] $Name)
  if ($Name.Contains('--') -or [Uri]::EscapeDataString($Name).Replace('%3A', ':').Contains('%')) {
    return 'base64:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Name))
  }
  return $Name
}

function Get-CallerTierMappedLabel {
  param([Parameter(Mandatory)] $Tiering, [Parameter(Mandatory)][string] $Name)
  foreach ($issuer in @('entra', 'okta')) {
    if (-not $Tiering.$issuer.enabled) { continue }
    foreach ($mapping in $Tiering.$issuer.mappings) {
      if ($mapping.tier -ceq $Name) { return Get-CallerTierCommentLabel $mapping.claimValue }
    }
  }
  Get-CallerTierCommentLabel $Name
}

function Get-CallerMonthlyCounterExpression {
  param([Parameter(Mandatory)][Xml.XmlElement] $Limiter)
  $expression = $Limiter.GetAttribute('counter-key')
  if ($expression -ceq '@((string)context.Variables["byokGroupMonthlyCounterKey"])') {
    $setters = @($Limiter.SelectNodes('preceding-sibling::set-variable[@name="byokGroupMonthlyCounterKey"]'))
    if ($setters.Count -ne 1) { throw 'A compact monthly limiter requires one preceding counter setter.' }
    return $setters[0].GetAttribute('value')
  }
  $expression
}
