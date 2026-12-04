<#
.SYNOPSIS
  Creates the Okta pilot population in Active Directory: one OU, one group,
  and eight persona users whose job titles drive Okta group rules.

.DESCRIPTION
  The Okta Integrator Free Plan allows 10 active users, so Okta imports only
  this OU, not the whole directory. Each persona exists to exercise one
  identity pattern:

    Analyst I / II / III, Detection Engineer, Platform Admin
        role-based access: AD title -> Okta group rule -> app role
    The mover   starts as SOC Analyst I; later her title changes in AD
    The leaver  is disabled in AD later, to watch access disappear
    The contractor  has an account end date (90 days) and employeeType

  AD stays the source of truth (standing in for an HR system): titles and
  status are changed here, never in Okta.

  Safe to re-run: anything that already exists is skipped, not changed.
  Rehearse first with -WhatIf; nothing is created in that mode.

  Run on DC01 (or a machine with RSAT) in an elevated PowerShell, as an
  account allowed to create users in OU=Users,OU=BIIRA. One temporary
  password is asked for at the prompt (never stored in this file); every
  account must change it at first sign-in.

.EXAMPLE
  .\New-OktaPilotUsers.ps1 -WhatIf     # rehearsal: shows what it would do
  .\New-OktaPilotUsers.ps1             # creates the OU, group and users
#>
[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

$Root       = (Get-ADDomain).DistinguishedName      # DC=corp,DC=biirabank,DC=com
$UsersOU    = "OU=Users,OU=BIIRA,$Root"
# The group lives in the pilot OU too, so Okta's group import can be scoped to this
# one OU. Pointing Okta at OU=SecurityGroups would also sync the tiered admin groups,
# which Okta does not need (least privilege applies to what is synced, too).
$GroupsOU   = "OU=Okta Pilot,OU=Users,OU=BIIRA,$Root"
$PilotName  = 'Okta Pilot'
$PilotOU    = "OU=$PilotName,$UsersOU"
$GroupName  = 'SG-OKTA-Pilot'
$UpnSuffix  = 'biirabank.com'
$Done       = if ($WhatIfPreference) { 'would be created' } else { 'created' }   # honest wording in a rehearsal

# The eight personas. Role = what the persona is for in the lab.
$Personas = @(
  @{ Given='Ama';   Surname='Mensah';  Title='SOC Analyst I';                    Type='Employee';   Id='BB1001'; Role='role mapping' }
  @{ Given='Kwame'; Surname='Boateng'; Title='SOC Analyst II';                   Type='Employee';   Id='BB1002'; Role='role mapping' }
  @{ Given='Efua';  Surname='Owusu';   Title='SOC Analyst III';                  Type='Employee';   Id='BB1003'; Role='role mapping' }
  @{ Given='Kofi';  Surname='Asante';  Title='Detection Engineer';               Type='Employee';   Id='BB1004'; Role='role mapping, two-group conflict' }
  @{ Given='Yaw';   Surname='Darko';   Title='Security Platform Administrator';  Type='Employee';   Id='BB1005'; Role='privileged access' }
  @{ Given='Abena'; Surname='Osei';    Title='SOC Analyst I';                    Type='Employee';   Id='BB1006'; Role='the mover' }
  @{ Given='Kojo';  Surname='Appiah';  Title='SOC Analyst II';                   Type='Employee';   Id='BB1007'; Role='the leaver' }
  @{ Given='Esi';   Surname='Quaye';   Title='Security Contractor';              Type='Contractor'; Id='BB1008'; Role='contractor, end date' }
)

# 1. The parent OU must already exist; this script does not invent structure above it.
if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$UsersOU'")) {
  throw "Parent OU not found: $UsersOU"
}

# 2. The pilot OU, protected from accidental deletion like the rest of the tree.
if (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$PilotOU'") {
  Write-Host "OU exists, skipped:    $PilotOU"
} else {
  New-ADOrganizationalUnit -Name $PilotName -Path $UsersOU -ProtectedFromAccidentalDeletion $true `
    -Description 'Okta Integrator pilot: the only OU Okta imports (10-user plan limit)'
  Write-Host "OU $Done`:  $PilotOU"
}

# 3. The pilot group, inside the pilot OU (created in step 2, so it exists by now).
if (Get-ADGroup -Filter "Name -eq '$GroupName'") {
  Write-Host "Group exists, skipped: $GroupName"
} else {
  New-ADGroup -Name $GroupName -Path $GroupsOU -GroupScope Global -GroupCategory Security `
    -Description 'Okta pilot users (members of OU=Okta Pilot)'
  Write-Host "Group $Done`:  $GroupName"
}

# 4. One temporary password for the batch, typed at the prompt, never written down here.
#    Skipped in -WhatIf mode, where no account is created.
$TempPassword = $null
if (-not $WhatIfPreference) {
  $TempPassword = Read-Host -AsSecureString 'Temporary password for the pilot users (must meet the domain policy)'
}

# 5. The users. sAMAccountName and UPN use first.last; mail matches the UPN, so
#    Okta's username and email agree, and Cloudflare's catch-all delivers it.
foreach ($p in $Personas) {
  $sam  = ('{0}.{1}' -f $p.Given, $p.Surname).ToLower()
  $upn  = "$sam@$UpnSuffix"
  if (Get-ADUser -Filter "SamAccountName -eq '$sam'") {
    Write-Host "User exists, skipped:  $upn"
    continue
  }
  $params = @{
    Name                  = "$($p.Given) $($p.Surname)"
    GivenName             = $p.Given
    Surname               = $p.Surname
    DisplayName           = "$($p.Given) $($p.Surname)"
    SamAccountName        = $sam
    UserPrincipalName     = $upn
    EmailAddress          = $upn
    Title                 = $p.Title
    Department            = 'IT Security'
    Company               = 'Biira Bank'
    EmployeeID            = $p.Id
    Description           = "Okta pilot persona: $($p.Role)"
    OtherAttributes       = @{ employeeType = $p.Type }
    Path                  = $PilotOU
    AccountPassword       = $TempPassword
    Enabled               = $true
    ChangePasswordAtLogon = $true
  }
  if ($p.Type -eq 'Contractor') { $params.AccountExpirationDate = (Get-Date).Date.AddDays(90) }

  New-ADUser @params
  if (-not $WhatIfPreference) { Add-ADGroupMember -Identity $GroupName -Members $sam }
  Write-Host ("User {0}:  {1,-32} {2}" -f $Done, $upn, $p.Title)
}

# 6. Proof: read back what AD now holds, instead of trusting the run.
if (-not $WhatIfPreference) {
  Write-Host "`nWhat AD now holds in $PilotOU :"
  Get-ADUser -SearchBase $PilotOU -Filter * -Properties Title, EmployeeID, employeeType, AccountExpirationDate, MemberOf |
    Sort-Object EmployeeID |
    Select-Object UserPrincipalName, Title, EmployeeID, employeeType, Enabled,
      @{ n='Expires'; e={ if ($_.AccountExpirationDate) { $_.AccountExpirationDate.ToString('yyyy-MM-dd') } else { '-' } } },
      @{ n='InPilotGroup'; e={ [bool]($_.MemberOf -match "^CN=$GroupName,") } } |
    Format-Table -AutoSize
}
