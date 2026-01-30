param(
    [Parameter(Mandatory=$false)]
    [ValidateSet("dev", "test", "prod")]
    [string]$Environment = "dev",
    
    [Parameter(Mandatory=$false)]
    [string]$ProjectName = "twin"
)

$ErrorActionPreference = "Stop"

# Color output functions
function Write-Step { param([string]$Message) Write-Host "`n[STEP] $Message" -ForegroundColor Cyan }
function Write-Success { param([string]$Message) Write-Host "[✓] $Message" -ForegroundColor Green }
function Write-Warning { param([string]$Message) Write-Host "[!] $Message" -ForegroundColor Yellow }
function Write-Error-Message { param([string]$Message) Write-Host "[✗] $Message" -ForegroundColor Red }

Write-Host "`n========================================" -ForegroundColor Green
Write-Host "  Deploying $ProjectName to $Environment" -ForegroundColor Green
Write-Host "========================================`n" -ForegroundColor Green

# Navigate to project root
$ProjectRoot = Split-Path $PSScriptRoot -Parent
Set-Location $ProjectRoot

#region AWS Prerequisites Check
Write-Step "Validating AWS Prerequisites..."

# Check AWS CLI is installed
try {
    $null = aws --version
    Write-Success "AWS CLI is installed"
} catch {
    Write-Error-Message "AWS CLI is not installed. Install from: https://aws.amazon.com/cli/"
    exit 1
}

# Check AWS credentials are configured
try {
    $identity = aws sts get-caller-identity 2>&1 | ConvertFrom-Json
    Write-Success "AWS credentials configured for: $($identity.Arn)"
} catch {
    Write-Error-Message "AWS credentials not configured. Run 'aws configure'"
    exit 1
}

# Check AWS region
$awsRegion = aws configure get region
if (-not $awsRegion) {
    Write-Warning "No default AWS region set. Using us-west-2"
    $awsRegion = "us-west-2"
} else {
    Write-Success "AWS Region: $awsRegion"
}

# Check Docker is running (needed for Lambda build)
Write-Step "Checking Docker..."
try {
    $null = docker ps 2>&1
    Write-Success "Docker is running"
} catch {
    Write-Error-Message "Docker is not running. Start Docker Desktop and try again."
    exit 1
}
#endregion

#region Build Lambda Package
Write-Step "Building Lambda deployment package..."
Set-Location backend

# Check if deploy.py exists
if (-not (Test-Path "deploy.py")) {
    Write-Error-Message "deploy.py not found in backend directory"
    exit 1
}

# Build Lambda package
try {
    if (Get-Command uv -ErrorAction SilentlyContinue) {
        uv run deploy.py
    } else {
        python deploy.py
    }
    
    # Verify zip was created
    if (-not (Test-Path "lambda-deployment.zip")) {
        Write-Error-Message "Lambda package build failed - zip file not created"
        exit 1
    }
    
    $zipSize = (Get-Item "lambda-deployment.zip").Length / 1MB
    Write-Success "Lambda package created: $([math]::Round($zipSize, 2)) MB"
} catch {
    Write-Error-Message "Failed to build Lambda package: $_"
    exit 1
}

Set-Location $ProjectRoot
#endregion

#region Terraform Deployment
Write-Step "Initializing Terraform..."
Set-Location terraform

# Initialize Terraform
#terraform init -input=false
#if ($LASTEXITCODE -ne 0) {
#    Write-Error-Message "Terraform init failed"
#    exit 1
#}
#Write-Success "Terraform initialized"

# New lines:
$awsAccountId = aws sts get-caller-identity --query Account --output text
$awsRegion = if ($env:DEFAULT_AWS_REGION) { $env:DEFAULT_AWS_REGION } else { "us-east-1" }
terraform init -input=false `
  -backend-config="bucket=twin-terraform-state-$awsAccountId" `
  -backend-config="key=$Environment/terraform.tfstate" `
  -backend-config="region=$awsRegion" `
  -backend-config="dynamodb_table=twin-terraform-locks" `
  -backend-config="encrypt=true"

# Create or select workspace
Write-Step "Managing Terraform workspace: $Environment"
$workspaceExists = terraform workspace list | Select-String -Pattern "\s+$Environment$"
if (-not $workspaceExists) {
    Write-Host "Creating new workspace: $Environment" -ForegroundColor Yellow
    terraform workspace new $Environment
} else {
    Write-Host "Selecting existing workspace: $Environment" -ForegroundColor Yellow
    terraform workspace select $Environment
}

if ($LASTEXITCODE -ne 0) {
    Write-Error-Message "Failed to manage workspace"
    exit 1
}
Write-Success "Using workspace: $Environment"

# Determine var file and variables
Write-Step "Applying Terraform configuration..."

if ($Environment -eq "prod") {
    # Production - use prod.tfvars
    if (-not (Test-Path "prod.tfvars")) {
        Write-Error-Message "prod.tfvars not found! Create it first."
        exit 1
    }
    Write-Host "Using prod.tfvars" -ForegroundColor Yellow
    terraform apply -var-file="prod.tfvars" -auto-approve
} elseif ($Environment -eq "test") {
    # Test - use test.tfvars or inline variables
    if (Test-Path "test.tfvars") {
        Write-Host "Using test.tfvars" -ForegroundColor Yellow
        terraform apply -var-file="test.tfvars" -auto-approve
    } else {
        Write-Warning "test.tfvars not found, using inline variables"
        terraform apply `
            -var="project_name=$ProjectName" `
            -var="environment=$Environment" `
            -var="aws_region=$awsRegion" `
            -auto-approve
    }
} else {
    # Dev - use inline variables
    Write-Host "Using inline variables for dev" -ForegroundColor Yellow
    terraform apply `
        -var="project_name=$ProjectName" `
        -var="environment=$Environment" `
        -var="aws_region=$awsRegion" `
        -auto-approve
}

if ($LASTEXITCODE -ne 0) {
    Write-Error-Message "Terraform apply failed!"
    exit 1
}
Write-Success "Terraform apply completed"
#endregion

#region Get Terraform Outputs
Write-Step "Retrieving Terraform outputs..."

# Function to safely get Terraform output
function Get-TerraformOutput {
    param([string]$OutputName)
    try {
        $value = terraform output -raw $OutputName 2>$null
        if ($LASTEXITCODE -eq 0 -and $value) {
            return $value
        }
        return $null
    } catch {
        return $null
    }
}

$ApiUrl = Get-TerraformOutput "api_gateway_url"
$FrontendBucket = Get-TerraformOutput "s3_frontend_bucket"
$CfUrl = Get-TerraformOutput "cloudfront_url"
$LambdaName = Get-TerraformOutput "lambda_function_name"
$CustomUrl = Get-TerraformOutput "custom_domain_url"

# Validate critical outputs
$criticalMissing = @()
if (-not $FrontendBucket) { $criticalMissing += "s3_frontend_bucket" }
if (-not $ApiUrl) { $criticalMissing += "api_gateway_url" }

if ($criticalMissing.Count -gt 0) {
    Write-Warning "Missing critical Terraform outputs: $($criticalMissing -join ', ')"
    Write-Host "This might indicate Terraform resources weren't created successfully." -ForegroundColor Yellow
}
#endregion

#region AWS Resource Validation
Write-Step "Validating AWS resources..."

# Validate S3 bucket exists
if ($FrontendBucket) {
    try {
        aws s3 ls "s3://$FrontendBucket" --max-items 1 2>$null
        if ($LASTEXITCODE -eq 0) {
            Write-Success "S3 bucket verified: $FrontendBucket"
        } else {
            Write-Warning "S3 bucket not accessible: $FrontendBucket"
        }
    } catch {
        Write-Warning "Could not verify S3 bucket"
    }
}

# Validate Lambda function exists
if ($LambdaName) {
    try {
        $lambdaInfo = aws lambda get-function --function-name $LambdaName 2>&1 | ConvertFrom-Json
        if ($lambdaInfo) {
            Write-Success "Lambda function verified: $LambdaName"
        }
    } catch {
        Write-Warning "Could not verify Lambda function"
    }
}

# Validate API Gateway
if ($ApiUrl) {
    try {
        $response = Invoke-WebRequest -Uri "$ApiUrl/health" -TimeoutSec 10 -UseBasicParsing -ErrorAction Stop
        if ($response.StatusCode -eq 200) {
            Write-Success "API Gateway is responding: $ApiUrl/health"
        }
    } catch {
        Write-Warning "API Gateway health check failed - it may still be initializing"
    }
}
#endregion

#region Frontend Build & Deploy
if ($FrontendBucket) {
    Write-Step "Building and deploying frontend..."
    Set-Location "$ProjectRoot\frontend"

    # Create production environment file with API URL
    if ($ApiUrl) {
        Write-Host "Setting API URL: $ApiUrl" -ForegroundColor Yellow
        "NEXT_PUBLIC_API_URL=$ApiUrl" | Out-File .env.production -Encoding utf8
        Write-Success "API URL configured"
    } else {
        Write-Warning "No API URL available - frontend may not work correctly"
    }

    # Install dependencies
    Write-Host "Installing npm dependencies..." -ForegroundColor Yellow
    npm install --silent
    if ($LASTEXITCODE -ne 0) {
        Write-Error-Message "npm install failed"
        exit 1
    }

    # Build frontend
    Write-Host "Building Next.js frontend..." -ForegroundColor Yellow
    npm run build
    if ($LASTEXITCODE -ne 0) {
        Write-Error-Message "Frontend build failed"
        exit 1
    }
    Write-Success "Frontend built successfully"

    # Deploy to S3
    Write-Host "Deploying to S3: $FrontendBucket" -ForegroundColor Yellow
    aws s3 sync .\out "s3://$FrontendBucket/" --delete
    if ($LASTEXITCODE -ne 0) {
        Write-Error-Message "S3 deployment failed"
        exit 1
    }
    Write-Success "Frontend deployed to S3"

    Set-Location $ProjectRoot
} else {
    Write-Warning "Skipping frontend deployment - no S3 bucket found"
}
#endregion

#region CloudFront Cache Invalidation
if ($CfUrl) {
    Write-Step "Invalidating CloudFront cache..."
    
    # Get CloudFront distribution ID
    $cfDistId = Get-TerraformOutput "cloudfront_distribution_id"
    
    if ($cfDistId) {
        try {
            $invalidation = aws cloudfront create-invalidation `
                --distribution-id $cfDistId `
                --paths "/*" 2>&1 | ConvertFrom-Json
            
            if ($invalidation.Invalidation.Id) {
                Write-Success "CloudFront invalidation created: $($invalidation.Invalidation.Id)"
                Write-Host "Note: Cache invalidation takes 5-15 minutes to complete" -ForegroundColor Yellow
            }
        } catch {
            Write-Warning "Could not create CloudFront invalidation: $_"
        }
    } else {
        Write-Warning "CloudFront distribution ID not available - skipping cache invalidation"
    }
}
#endregion

#region Deployment Summary
Write-Host "`n========================================" -ForegroundColor Green
Write-Host "  Deployment Summary - $Environment" -ForegroundColor Green
Write-Host "========================================`n" -ForegroundColor Green

if ($CfUrl) {
    Write-Host "🌐 CloudFront URL  : " -NoNewline -ForegroundColor Cyan
    Write-Host "https://$CfUrl" -ForegroundColor White
}

if ($CustomUrl) {
    Write-Host "🔗 Custom Domain   : " -NoNewline -ForegroundColor Cyan
    Write-Host "https://$CustomUrl" -ForegroundColor White
}

if ($ApiUrl) {
    Write-Host "⚡ API Gateway     : " -NoNewline -ForegroundColor Cyan
    Write-Host "$ApiUrl" -ForegroundColor White
}

if ($LambdaName) {
    Write-Host "λ  Lambda Function : " -NoNewline -ForegroundColor Cyan
    Write-Host "$LambdaName" -ForegroundColor White
}

if ($FrontendBucket) {
    Write-Host "📦 S3 Bucket       : " -NoNewline -ForegroundColor Cyan
    Write-Host "$FrontendBucket" -ForegroundColor White
}

if (-not ($CfUrl -or $ApiUrl)) {
    Write-Host "`n⚠️  No outputs available. Run 'terraform output' manually." -ForegroundColor Yellow
} else {
    Write-Host "`n✅ Deployment completed successfully!" -ForegroundColor Green
    
    if ($Environment -eq "prod") {
        Write-Host "`n📝 Next steps:" -ForegroundColor Yellow
        Write-Host "   1. Test your site at the URLs above" -ForegroundColor Gray
        Write-Host "   2. Monitor CloudWatch logs for any errors" -ForegroundColor Gray
        Write-Host "   3. Set up billing alerts if not already configured" -ForegroundColor Gray
    }
}
#endregion