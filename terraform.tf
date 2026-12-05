terraform {
  required_version = ">= 1.13"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.34"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.13"
    }
  }
}
