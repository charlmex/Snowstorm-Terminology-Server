# Snowstorm-Terminology-Server
This document provides a step-by-step guide to deploying the Snowstorm terminology server in a Kubernetes cluster managed by ArgoCD. 
# Snowstorm Deployment

This repository contains the deployment configurations for the Snowstorm terminology server using Kubernetes.

## Overview

The deployment consists of:
- **Snowstorm** application with Elasticsearch backend.
- Utilizes existing **Traefik Ingress Controller** and **Traefik Forward Auth** for Keycloak authentication.

## Prerequisites

- Kubernetes cluster with ArgoCD installed
- Existing Traefik Ingress Controller
- Deployed Traefik Forward Auth for Keycloak
- Running Keycloak instance for authentication

## Deployment Instructions

1. **Push the changes** to your Git repository.
2. **Create an ArgoCD application** that points to this repository and deploy the configurations.

## Ingress Configuration

The Ingress resource references the existing Traefik middleware for authentication. Ensure that the middleware is properly configured to use Keycloak.
